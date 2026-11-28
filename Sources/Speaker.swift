import AVFoundation
import NaturalLanguage
import os

final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let voiceKey = "voiceIdentifier"
    static let speedKey = "speed"

    @Published var isSpeaking = false
    @Published var isPaused = false
    @Published var currentIndex = 0
    @Published private(set) var sentenceCount = 0
    @Published var currentSentence = ""
    @Published var currentWordRange: NSRange?   // within currentSentence

    @Published var voiceID: String { didSet { UserDefaults.standard.set(voiceID, forKey: Self.voiceKey); if voiceID != oldValue { voiceChanged() } } }
    @Published var speed: Double {
        didSet {
            UserDefaults.standard.set(speed, forKey: Self.speedKey)
            #if KOKORO
            if kokoroActive { kokoro.setRate(speed); log("speed -> \(String(format: "%.2f", speed))x (live, no resynthesis)"); return }
            #endif
            if mlxActive { mlx.setRate(speed); log("speed -> \(String(format: "%.2f", speed))x (live, no resynthesis)"); return }
            scheduleRestart()
        }
    }

    @Published var voices: [VoiceInfo] = []
    @Published var voiceGroups: [VoiceGroup] = []
    static let autoUpgradedKey = "autoUpgradedVoice"
    static let autoUpgradedKokoroKey = "autoUpgradedKokoro"
    /// True while the Kokoro backend (not AVSpeechSynthesizer) owns playback (always false without Kokoro).
    var kokoroActive = false
    #if KOKORO
    lazy var kokoro: KokoroPlayer = {
        let k = KokoroPlayer()
        k.count = { [unowned self] in self.sentences.count }
        k.text = { [unowned self] in self.sentences[$0] }
        k.paragraph = { [unowned self] in self.paragraphs[$0] }
        k.onSentence = { [unowned self] in self.kokoroSentence($0) }
        k.onWord = { [unowned self] i, r in
            guard i == self.currentIndex else { return }
            self.currentWordRange = r; self.onWord?(r); self.onWordAt?(i, r)
            if self.pendingStop != nil { self.firePendingStop() }
        }
        k.onFinished = { [unowned self] in self.finish(); self.endedAtEnd = true; self.onQueueEnd?() }
        k.onPreparing = { [unowned self] on in
            if on { self.notice = "Preparing voice\u{2026}" } else if self.notice == "Preparing voice\u{2026}" { self.notice = nil }
        }
        k.onEngineReset = { [unowned self] in if self.isSpeaking && !self.isPaused { self.speak(at: self.currentIndex) } }
        return k
    }()
    #endif

    /// True while the MLX backend (Qwen3 / Phonon through the helper process) owns playback; `mlxFailed` = fell back to Apple for the session.
    var mlxActive = false, mlxFailed = false
    lazy var mlx: MLXPlayer = makeMLXPlayer()

    private let synth = AVSpeechSynthesizer()
    var sentences: [String] = []
    var paragraphs: [Int] = []          // paragraph index per sentence
    var endedAtEnd = false              // queue ran dry; append() resumes playback
    var pendingStop: (() -> Void)?
    /// Bumped on every load; lets Reader notice that someone else replaced the queue.
    private(set) var loadGeneration = 0
    /// Called (main thread) whenever a sentence starts being spoken.
    var onSentenceStart: ((Int, String) -> Void)?
    /// Called (main thread) for each word about to be spoken: range within the current sentence string (UTF-16).
    var onWord: ((NSRange) -> Void)?
    /// Same as onWord but also carries the sentence index (Reader uses it to spot the last word of a page).
    var onWordAt: ((Int, NSRange) -> Void)?
    /// Called (main thread) when "next paragraph" is requested while already in the last loaded paragraph.
    var onNeedNext: (() -> Void)?
    var paraStart: (para: Int, at: Date) = (-1, .distantPast)
    private var lastBackTap = Date.distantPast
    /// Called (main thread) when the queue has played to its end (no more sentences to speak).
    var onQueueEnd: (() -> Void)?
    private var currentUtterance: AVSpeechUtterance?
    /// Sentences covered by the current utterance (segStart..<segEnd) and each one's UTF-16 offset inside the utterance string.
    private var segStart = 0, segEnd = 0
    private var segOffsets: [Int] = []
    private static let maxUtteranceChars = 600
    private var restartWork: DispatchWorkItem?
    /// True from a voice change until playback has been restarted with the new voice.
    private(set) var voiceDirty = false
    /// Sentence index that is being re-spoken because of a voice switch (Reader/SelfTest treat that repeat as expected); consumed once.
    var voiceRestartIndex: Int?
    let logger = Logger(subsystem: "com.andrewweiland.readaloud", category: "speaker")
    let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/ReadAloud.log")

    /// Transient message shown instead of "Idle" (e.g. "Nothing to read here"); cleared by load(text:).
    @Published var statusMessage: String?
    /// Persistent one-line problem/hint ("Window closed — paused"); shown in the popover and control bar; cleared by load and by resuming.
    @Published var notice: String?

    /// True if an Enhanced or Premium voice is installed.
    var hasNaturalVoice: Bool { voices.contains { $0.qualityRank >= 2 } }

    var status: String {
        if let m = statusMessage, !isSpeaking && !isPaused { return m }
        if sentenceCount == 0 || (!isSpeaking && !isPaused) { return "Idle" }
        return "\(isPaused ? "Paused" : "Speaking") \(currentIndex + 1)/\(sentenceCount)"
    }

    override init() {
        let saved = UserDefaults.standard.string(forKey: Self.voiceKey)
        let all = Self.installedVoices()
        voiceID = Self.initialVoice(saved: saved, all: all)
        let s = UserDefaults.standard.double(forKey: Self.speedKey)
        speed = s == 0 ? 1.0 : min(2.5, max(0.5, s))

        super.init()
        synth.delegate = self
        let v = all.first { $0.id == voiceID }
        log("launch: restored voice=\(v?.name ?? "none") [\(v?.quality ?? "-")] id=\(voiceID) speed=\(String(format: "%.2f", speed))x saved=\(saved != nil)")
        reloadVoices(reason: "launch")
        NotificationCenter.default.addObserver(forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reloadVoices(reason: "availableVoicesDidChange")
        }
    }

    // MARK: Loading and transport

    func load(text: String) {
        var items: [SpeakItem] = []
        for (p, para) in text.components(separatedBy: .newlines).enumerated() {
            for s in Self.split(para) { items.append(SpeakItem(text: s, paragraph: p)) }
        }
        load(items: items)
    }

    func load(items: [SpeakItem]) {
        stopCurrent()
        #if KOKORO
        KokoroCache.shared.reset()
        #endif
        pendingStop = nil
        loadGeneration += 1
        endedAtEnd = false
        statusMessage = nil
        notice = nil
        sentences = items.map(\.text)
        paragraphs = items.map(\.paragraph)
        sentenceCount = sentences.count
        currentIndex = 0
        paraStart = (-1, .distantPast); lastBackTap = .distantPast
        currentSentence = sentences.first ?? ""
        currentWordRange = nil
        isSpeaking = false
        isPaused = false
    }

    /// Adds sentences to the end of the queue without interrupting playback (resumes if the queue had run dry).
    func append(items: [SpeakItem]) {
        guard !items.isEmpty else { return }
        let old = sentences.count
        sentences += items.map(\.text)
        paragraphs += items.map(\.paragraph)
        sentenceCount = sentences.count
        if endedAtEnd && !isPaused { speak(at: old); return }
        #if KOKORO
        if kokoroActive { kokoro.queueGrew() }
        #endif
        if mlxActive { mlx.queueGrew() }
    }

    /// Back button: start of the current paragraph; if that start was just reached (< 2 s) or back was tapped again within 1.5 s, the previous paragraph.
    func previousParagraph() {
        guard !sentences.isEmpty else { return }
        let now = Date(), p = paragraphs[currentIndex]
        var start = currentIndex
        while start > 0 && paragraphs[start - 1] == p { start -= 1 }
        let recent = (paraStart.para == p && now.timeIntervalSince(paraStart.at) < 2) || now.timeIntervalSince(lastBackTap) < 1.5
        lastBackTap = now
        if recent && start > 0 {
            let pp = paragraphs[start - 1]
            while start > 0 && paragraphs[start - 1] == pp { start -= 1 }
        }
        notice = nil
        speak(at: start)
    }

    /// Forward button: start of the next paragraph; in the last loaded paragraph, asks Reader for the next page.
    func nextParagraph() {
        guard !sentences.isEmpty else { return }
        let p = paragraphs[currentIndex]
        if let n = (currentIndex + 1..<sentences.count).first(where: { paragraphs[$0] != p }) { notice = nil; speak(at: n) }
        else { onNeedNext?() }
    }

    /// Jump to a queued sentence and play (also when paused).
    func jump(to i: Int) {
        guard i >= 0, i < sentences.count else { return }
        notice = nil
        speak(at: i)
    }

    /// Silences speech but keeps the queue; the next append() starts playing again (used while the next page loads after a skip).
    func hold() {
        stopCurrent(); isSpeaking = false; isPaused = false; currentWordRange = nil; endedAtEnd = true
    }

    /// Stops at the next word boundary (or immediately if idle), then calls completion on the main thread.
    func stopAfterCurrentWord(_ completion: @escaping () -> Void) {
        guard isSpeaking, !isPaused else { finish(); completion(); return }
        pendingStop = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.firePendingStop() }
    }

    func firePendingStop() {
        guard let cb = pendingStop else { return }
        pendingStop = nil
        stopCurrent(); finish(); cb()
    }

    /// Full stop: silences speech and empties the queue, so the app reads as idle ("Ready").
    func stop() { load(items: []) }

    func play() {
        guard !sentences.isEmpty else { return }
        if voiceDirty, isSpeaking {   // voice changed while paused (or during the debounce): continue the same sentence with the new voice
            notice = nil; isPaused = false; voiceRestartIndex = currentIndex; speak(at: min(currentIndex, sentences.count - 1)); return
        }
        if isPaused {
            notice = nil
            synth.continueSpeaking()
            isPaused = false
            #if KOKORO
            if kokoroActive { kokoro.resume(); return }
            #endif
            if mlxActive { mlx.resume(); return }
            if currentUtterance == nil { speak(at: currentIndex) }
        } else if !isSpeaking {
            speak(at: currentIndex >= sentences.count ? 0 : currentIndex)
        }
    }

    func pause() {
        guard isSpeaking, !isPaused else { return }
        #if KOKORO
        if kokoroActive { kokoro.pause() }
        #endif
        if mlxActive { mlx.pause() }
        synth.pauseSpeaking(at: .word)
        isPaused = true
    }

    func togglePlayPause() { (isSpeaking && !isPaused) ? pause() : play() }

    func back() { guard !sentences.isEmpty else { return }; speak(at: max(0, currentIndex - 1)) }

    func forward() {
        guard !sentences.isEmpty, currentIndex + 1 < sentences.count else { return }
        speak(at: currentIndex + 1)
    }

    private func stopCurrent() {
        currentUtterance = nil   // delegate ignores callbacks for utterances that are no longer current
        #if KOKORO
        if kokoroActive { kokoro.stop() }
        kokoroActive = false
        #endif
        if mlxActive { mlx.stop() }
        mlxActive = false
        synth.stopSpeaking(at: .immediate)
    }

    /// Called on wake: the audio engines / MLX helper may be dead. Keeps the position, leaves playback paused (play resumes at the same sentence).
    func recoverAfterWake(simulateDeath: Bool) {
        let wasSpeaking = isSpeaking, idx = currentIndex
        restartWork?.cancel(); pendingStop = nil
        if wasSpeaking { stopCurrent(); isSpeaking = true; isPaused = true }   // backends torn down; play() -> speak(at: currentIndex)
        #if KOKORO
        kokoro.resetEngineAfterWake(simulateDeath: simulateDeath)
        #endif
        mlx.resetEngineAfterWake(simulateDeath: simulateDeath)
        MLXManager.shared.recycleHelper()
        log("wake: recovered (wasSpeaking=\(wasSpeaking) position=\(idx + 1)/\(sentences.count) voice=\(voiceID))")
    }

    func speak(at index: Int) {
        voiceDirty = false
        stopCurrent()
        if synth.isPaused { synth.continueSpeaking() }
        guard index < sentences.count else { finish(); return }
        #if KOKORO
        if KokoroEngine.isAvailable, let sid = KokoroEngine.sid(of: voiceID) { speakKokoro(at: index, sid: sid); return }
        #endif
        if let m = Self.mlxVoice(of: voiceID) {
            if !mlxFailed { speakMLX(at: index, engine: m.engine, voice: m.voice); return }
            notice = fallbackNotice(m.engine)
        }
        if index == 0 || paragraphs[index - 1] != paragraphs[index] { paraStart = (paragraphs[index], Date()) }
        else if paragraphs[index] != paraStart.para { paraStart = (paragraphs[index], .distantPast) }
        // One utterance per run of sentences in the same paragraph (capped), so the voice keeps sentence-to-sentence prosody.
        var end = index + 1, total = sentences[index].utf16.count
        while end < sentences.count, paragraphs[end] == paragraphs[index],
              total + 1 + sentences[end].utf16.count <= Self.maxUtteranceChars {
            total += 1 + sentences[end].utf16.count; end += 1
        }
        segStart = index; segEnd = end; segOffsets = []
        var joined = ""
        var off = 0
        for k in index..<end {
            segOffsets.append(off)
            let t = Self.speakable(sentences[k])
            joined += (k > index ? " " : "") + t
            off += t.utf16.count + 1
        }
        let text = sentences[index]
        let u = AVSpeechUtterance(string: joined)
        u.voice = AVSpeechSynthesisVoice(identifier: appleVoiceID)
        u.rate = Self.rate(forSpeed: speed)
        u.preUtteranceDelay = 0
        u.postUtteranceDelay = 0.15
        currentUtterance = u
        currentIndex = index
        endedAtEnd = false
        currentSentence = text
        currentWordRange = nil
        isSpeaking = true
        isPaused = false
        log("utterance: sentences \(index + 1)\u{2013}\(end) (\(joined.utf16.count) chars)")
        log("sentence \(index + 1)/\(sentences.count): \(text.prefix(60))")
        synth.speak(u)
        onSentenceStart?(index, text)
    }

    /// Voice changed: never previews. Idle: nothing to do. Reading: silence the old engine now and, after a short debounce, continue the
    /// same sentence (from its start) with the new voice; the queue, Reader state and highlight stay as they are. Paused: stay paused, play() continues.
    private func voiceChanged() {
        restartWork?.cancel()
        guard isSpeaking, !sentences.isEmpty else { log("voice -> \(voiceID) (idle, saved only)"); return }
        log("voice -> \(voiceID) while \(isPaused ? "paused" : "speaking") at sentence \(currentIndex + 1)/\(sentences.count)")
        voiceDirty = true
        pendingStop = nil
        stopCurrent()   // cancels the old engine's synthesis (generation tokens / request ids) so no old-voice audio plays afterwards
        guard !isPaused else { return }
        let gen = loadGeneration
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.loadGeneration == gen, self.isSpeaking, !self.isPaused, self.voiceDirty else { return }
            self.voiceRestartIndex = self.currentIndex
            self.log("voice switch: continuing at sentence \(self.currentIndex + 1) with \(self.voiceID)")
            self.speak(at: self.currentIndex)
        }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// Voice/speed changed while speaking: restart at the current sentence once the slider settles.
    private func scheduleRestart() {
        restartWork?.cancel()
        var live = currentUtterance != nil
        #if KOKORO
        live = live || kokoroActive
        #endif
        live = live || mlxActive
        guard isSpeaking, !isPaused, live else { return }
        let gen = loadGeneration
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.loadGeneration == gen, self.isSpeaking, !self.isPaused else { return }
            self.speak(at: self.currentIndex)
        }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    func finish() {
        isSpeaking = false
        isPaused = false
        currentWordRange = nil
        currentUtterance = nil
        #if KOKORO
        kokoroActive = false
        #endif
        mlxActive = false
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard utterance === self.currentUtterance, !self.segOffsets.isEmpty else { return }
            var k = 0
            while k + 1 < self.segOffsets.count && self.segOffsets[k + 1] <= range.location { k += 1 }
            let idx = self.segStart + k
            if idx != self.currentIndex {
                self.currentIndex = idx
                self.currentSentence = self.sentences[idx]
                self.currentWordRange = nil
                if self.paragraphs[idx] != self.paraStart.para { self.paraStart = (self.paragraphs[idx], Date()) }
                self.log("sentence \(idx + 1)/\(self.sentences.count): \(self.sentences[idx].prefix(60))")
                self.onSentenceStart?(idx, self.sentences[idx])
            }
            let loc = max(0, range.location - self.segOffsets[k])
            let len = min(range.length, max(0, self.sentences[idx].utf16.count - loc))
            let r = NSRange(location: loc, length: len)
            self.currentWordRange = r
            self.onWord?(r)
            self.onWordAt?(idx, r)
            if self.pendingStop != nil { self.firePendingStop() }
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard utterance === self.currentUtterance else { return }
            let next = self.segEnd
            if next < self.sentences.count { self.speak(at: next) } else { self.finish(); self.endedAtEnd = true; self.onQueueEnd?() }
        }
    }
}
