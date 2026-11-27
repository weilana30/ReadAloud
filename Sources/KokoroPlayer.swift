#if KOKORO
import AVFoundation

/// Plays Kokoro speech for Speaker's sentence queue: synthesizes sentence by sentence (one Speaker sentence per call, so
/// sentence boundaries are exact), schedules the audio gaplessly on AVAudioPlayerNode -> AVAudioUnitTimePitch, and reports
/// sentence/word progress from the player's sample clock. User speed is applied live as the time-pitch rate.
final class KokoroPlayer {
    // Provided by Speaker.
    var count: () -> Int = { 0 }
    var text: (Int) -> String = { _ in "" }
    var paragraph: (Int) -> Int = { _ in 0 }
    var onSentence: (Int) -> Void = { _ in }
    var onWord: (Int, NSRange) -> Void = { _, _ in }
    var onFinished: () -> Void = {}
    var onPreparing: (Bool) -> Void = { _ in }
    var onEngineReset: () -> Void = {}

    private struct Entry {
        let idx: Int
        let start: Int            // sample position on the player clock
        var len: Int              // speech samples (word estimates are normalised to this); provisional while a split sentence's tail is pending
        var total: Int            // len + paragraph-end silence
        let words: [(range: NSRange, from: Double)]   // start fraction of each word within `len`
    }

    private static let sr = Double(KokoroEngine.sampleRate)
    private let audio = AVAudioEngine(), node = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
    /// Gentle high shelf (-5 dB above 9 kHz): the vocoder's residual hiss lives there; speech clarity (< 8 kHz) is untouched.
    private let eq: AVAudioUnitEQ = {
        let e = AVAudioUnitEQ(numberOfBands: 1), b = e.bands[0]
        b.filterType = .highShelf; b.frequency = 9000; b.gain = -5; b.bypass = false
        return e
    }()
    private let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    private var wired = false
    private var timer: Timer?
    private var gen = 0
    private var sid = 3
    private(set) var rate: Float = 1 { didSet { applyRate() } }
    private var running = false, paused = false
    private var entries: [Entry] = []
    private var reported = 0                  // entries whose sentence start has been announced
    private var lastWord = -1                 // last announced word index within entries[reported - 1]
    private var nextSynth = 0, inFlight: Int?
    private var firstIdx = 0
    private var timelineEnd = 0
    private var asked = false
    private var deferred: [String] = []       // look-ahead sentences waiting for the synth queue to go idle
    private var idlePause: DispatchWorkItem?

    var isRunning: Bool { running }

    init() {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            appLog("kokoro: audio route changed, restarting playback")
            self.onEngineReset()
        }
    }

    // MARK: Transport

    func start(at index: Int, sid: Int, rate: Double) {
        stop()
        gen += 1
        self.sid = sid; self.rate = Float(rate)
        if !wired {
            audio.attach(node); audio.attach(pitch); audio.attach(eq)
            audio.connect(node, to: pitch, format: format)
            audio.connect(pitch, to: eq, format: format)
            audio.connect(eq, to: audio.mainMixerNode, format: format)
            wired = true
        }
        applyRate()
        idlePause?.cancel(); idlePause = nil
        let ta = Date()
        do { if !audio.isRunning { try audio.start(); appLog(String(format: "kokoro: audio engine started in %.0f ms", Date().timeIntervalSince(ta) * 1000)) } } catch { appLog("kokoro: audio engine failed: \(error)"); }
        node.play()
        running = true; paused = false
        firstIdx = index; nextSynth = index; asked = false
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common); timer = t
        pump()
    }

    func stop() {
        gen += 1
        timer?.invalidate(); timer = nil
        guard running || !entries.isEmpty else { return }
        running = false; paused = false
        KokoroEngine.shared.cancelAll()
        node.stop()
        // Keep the audio hardware running for a few seconds: restarting it costs time at the next page turn.
        idlePause?.cancel()
        let w = DispatchWorkItem { [weak self] in if let self, !self.running, self.audio.isRunning { self.audio.pause() } }
        idlePause = w; DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: w)
        entries = []; reported = 0; lastWord = -1; inFlight = nil; timelineEnd = 0
        onPreparing(false)
    }

    func pause() { guard running, !paused else { return }; paused = true; node.pause() }
    func resume() { guard running, paused else { return }; paused = false; node.play() }
    /// Time-pitch only runs when the speed is not 1.0 (bypassing it at 1.0 saves CPU and its latency/artifacts).
    private func applyRate() { pitch.rate = rate; pitch.bypass = abs(rate - 1) < 0.001 }

    func setRate(_ r: Double) { rate = Float(r) }

    /// Speaker appended sentences: keep synthesizing.
    func queueGrew() { if running { pump() } }

    // MARK: Synthesis pump (at most ~2 paragraphs buffered ahead)

    /// Seconds of speech still buffered ahead of the playhead (at the playback rate).
    private func buffered() -> Double {
        entries.isEmpty ? 0 : Double(max(0, timelineEnd - currentPos())) / Self.sr / Double(rate)
    }

    private func pump() {
        pumpDeferred()
        guard running, inFlight == nil, nextSynth < count() else { return }
        let playing = reported > 0 ? entries[reported - 1].idx : firstIdx
        guard paragraph(nextSynth) <= paragraph(playing) + 1 else { return }
        let idx = nextSynth, g = gen, engine = KokoroEngine.shared, cache = KokoroCache.shared, sid = self.sid
        inFlight = idx
        if engine.needsLoad && !asked { asked = true; onPreparing(true) }
        let t = Speaker.speakable(text(idx))
        let done: ([Float]?) -> Void = { [weak self] _ in
            guard let self, g == self.gen, self.inFlight == idx else { return }
            self.inFlight = nil; self.nextSynth = idx + 1
            self.pump()
        }
        guard t.contains(where: { $0.isLetter || $0.isNumber }) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, g == self.gen, self.inFlight == idx else { return }
                self.schedule(idx, []); done(nil)
            }
            return
        }
        // Split the sentence into short growing pieces when the buffered audio would not last until the whole sentence is synthesized (~0.035 s/char: start, jump, page turn, catching up) or the lead is already synthesized.
        if Fast.on, !cache.has(t, sid: sid), let ps = Speaker.leadChunks(t), buffered() < Double(t.count) * 0.035 + 0.3 || cache.has(ps[0], sid: sid) {
            var res = [[Float]?](repeating: nil, count: ps.count), ready = Set<Int>(), next = 0
            let leadFrac = max(0.1, min(0.7, Double(ps[0].count) / Double(max(1, t.count))))
            func progress() {
                guard g == self.gen, self.inFlight == idx else { return }
                while next < ps.count, ready.contains(next) {
                    let k = next; next += 1
                    if k == 0 { self.scheduleLead(idx, res[0] ?? [], leadFrac: leadFrac) }
                    else { self.scheduleTail(idx, res[k] ?? [], final: k == ps.count - 1) }
                }
                if next == ps.count { done(nil) }
            }
            appLog("kokoro: split #\(idx + 1) into \(ps.count) pieces: \"\(ps[0])\" | " + ps.dropFirst().map { "\($0.split(separator: " ").count)w" }.joined(separator: " "))
            for (k, piece) in ps.enumerated() {
                cache.get(piece, sid: sid, urgent: true, speculative: false) { res[k] = $0; ready.insert(k); progress() }
            }
        } else {
            cache.get(t, sid: sid, urgent: true, speculative: false) { [weak self] samples in
                guard let self, g == self.gen, self.inFlight == idx else { return }
                self.schedule(idx, samples ?? []); done(nil)
            }
        }
    }

    /// Pre-synthesizes the first sentences of an upcoming page into the cache (lead + remainder of each, as pump would split them).
    /// Non-urgent requests wait until the current queue is fully synthesized and a few seconds of audio are buffered.
    func speculate(_ sentences: [String], sid: Int, urgent: Bool) {
        guard Fast.on else { return }
        if !running { self.sid = sid }
        if urgent || !running { submit(sentences, urgent: urgent) } else { deferred += sentences }
    }

    private func submit(_ sentences: [String], urgent: Bool) {
        let cache = KokoroCache.shared, sid = self.sid
        for s in sentences {
            let t = Speaker.speakable(s)
            guard t.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            if let ps = Speaker.leadChunks(t) {
                for piece in ps { cache.get(piece, sid: sid, urgent: urgent, speculative: true, completion: nil) }
            } else { cache.get(t, sid: sid, urgent: urgent, speculative: true, completion: nil) }
        }
    }

    private func pumpDeferred() {
        guard !deferred.isEmpty, running, inFlight == nil, nextSynth >= count(), buffered() >= 2 else { return }
        let d = deferred; deferred = []
        submit(d, urgent: false)
    }

    func cancelSpeculation() { deferred = []; KokoroCache.shared.reset() }

    /// A page turn is starting: no look-ahead work may sit in front of the new page's first sentence.
    func prepareForTurn() {
        let l = KokoroEngine.shared.load
        appLog(String(format: "kokoro: synth queue at turn: running=%d pending=%d inFlight=%@ buffered=%.1fs", l.running, l.pending, inFlight.map { "#\($0 + 1)" } ?? "none", buffered()))
        deferred = []     // anything not yet started is for a page we are leaving
        KokoroEngine.shared.touch()
    }

    private func paraGap(_ idx: Int) -> Int {
        let sr = Self.sr
        if idx + 1 >= count() { return Int((Fast.on ? 0.1 : 0.3) * sr) }                       // last queued sentence (usually a page end)
        return paragraph(idx + 1) != paragraph(idx) ? Int(0.3 * sr) : 0
    }

    private func makeBuffer(_ samples: [Float], pad: Int) -> AVAudioPCMBuffer? {
        let total = samples.count + pad
        guard total > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)) else { return nil }
        buf.frameLength = AVAudioFrameCount(total)
        let p = buf.floatChannelData![0]
        p.update(repeating: 0, count: total)
        samples.withUnsafeBufferPointer { if let b = $0.baseAddress { p.update(from: b, count: samples.count) } }
        return buf
    }

    /// Wall-clock time at which the playhead reaches sample position `pos` of the player clock.
    private func wall(_ pos: Int) -> Date { Date().addingTimeInterval(Double(pos - currentPos()) / Self.sr / Double(rate)) }

    private func place(_ buf: AVAudioPCMBuffer, speechLen: Int, pad: Int, idx: Int, label: String) -> Int {
        let cur = currentPos(), start = max(timelineEnd, cur)
        if !entries.isEmpty {
            appLog(String(format: "kokoro: gap before #%d%@ = %.2fs", idx + 1, label, Double(max(0, start - timelineEnd)) / Self.sr / Double(rate)))
        }
        if let last = entries.last, last.idx != idx { TL.speechEnds(at: wall(last.start + last.len)) }
        timelineEnd = start + speechLen + pad
        node.scheduleBuffer(buf, completionHandler: nil)
        return start
    }

    private func schedule(_ idx: Int, _ samples: [Float]) {
        let len = samples.isEmpty ? Int(0.25 * Self.sr) : samples.count
        let pad = paraGap(idx)
        guard let buf = makeBuffer(samples, pad: len - samples.count + pad) else { return }
        let start = place(buf, speechLen: len, pad: pad, idx: idx, label: "")
        entries.append(Entry(idx: idx, start: start, len: len, total: len + pad, words: Self.wordTimes(text(idx))))
        TL.audioReady(idx)
    }

    /// First piece of a split sentence: starts playing right away; the entry's length is estimated until the tail is scheduled.
    private func scheduleLead(_ idx: Int, _ samples: [Float], leadFrac: Double) {
        let len = samples.isEmpty ? Int(0.2 * Self.sr) : samples.count
        guard let buf = makeBuffer(samples, pad: len - samples.count) else { return }
        let start = place(buf, speechLen: len, pad: 0, idx: idx, label: " (lead)")
        entries.append(Entry(idx: idx, start: start, len: Int(Double(len) / leadFrac), total: len, words: Self.wordTimes(text(idx))))
        TL.audioReady(idx)
    }

    /// Further pieces: scheduled right behind the previous one (gapless unless late); the last one fixes the sentence's real length.
    private func scheduleTail(_ idx: Int, _ samples: [Float], final: Bool) {
        guard let k = entries.indices.last, entries[k].idx == idx else { return }
        let len = samples.isEmpty ? Int(0.2 * Self.sr) : samples.count, pad = final ? paraGap(idx) : 0
        guard let buf = makeBuffer(samples, pad: len - samples.count + pad) else { return }
        let start = place(buf, speechLen: len, pad: pad, idx: idx, label: final ? " (last piece)" : " (piece)")
        entries[k].len = final ? start + len - entries[k].start : max(entries[k].len, start + len - entries[k].start)
        entries[k].total = entries[k].len + pad
    }

    // MARK: Progress

    private func currentPos() -> Int {
        guard let nt = node.lastRenderTime, let pt = node.playerTime(forNodeTime: nt) else { return 0 }
        return max(0, Int(pt.sampleTime))
    }

    private func tick() {
        guard running else { return }
        KokoroEngine.shared.touch()
        let pos = currentPos()
        while reported < entries.count, entries[reported].start <= pos { begin(reported); reported += 1 }
        if reported > 0 {
            let e = entries[reported - 1]
            if !e.words.isEmpty {
                let frac = e.len > 0 ? min(1, max(0, Double(pos - e.start) / Double(e.len))) : 1
                var w = lastWord
                while w + 1 < e.words.count, e.words[w + 1].from <= frac { w += 1 }
                if pos >= e.start + e.len { w = e.words.count - 1 }
                emit(e, upTo: max(w, 0))
            }
        }
        pump()
        if reported == entries.count, inFlight == nil, nextSynth >= count(), pos >= timelineEnd, !entries.isEmpty {
            appLog(String(format: "kokoro: audio end t=%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))
            if let last = entries.last { TL.speechEnds(at: wall(last.start + last.len)) }
            stop(); onFinished()
        }
    }

    private func begin(_ k: Int) {
        if k > 0 { let prev = entries[k - 1]; if !prev.words.isEmpty { emit(prev, upTo: prev.words.count - 1) } }
        lastWord = -1
        onPreparing(false)
        appLog(String(format: "kokoro: sentence start t=%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))
        TL.audioStart(entries[k].idx, at: wall(entries[k].start))
        onSentence(entries[k].idx)
    }

    private func emit(_ e: Entry, upTo w: Int) {
        guard w > lastWord, w < e.words.count else { return }
        lastWord = w
        onWord(e.idx, e.words[w].range)
    }

    /// Word start fractions inside a sentence: words weighted by character count plus a pause allowance after punctuation.
    static func wordTimes(_ sentence: String) -> [(range: NSRange, from: Double)] {
        let toks = WordMapper.tokenize(sentence).filter { !$0.norm.isEmpty }
        func weight(_ t: String) -> Double {
            var w = Double(t.count)
            switch t.last {
            case ",": w += 2.5
            case ";", ":": w += 3.5
            case ".", "!", "?", "…": w += 5
            case "—", "–": w += 2
            default: break
            }
            return w
        }
        let ws = toks.map { weight($0.text) }, total = ws.reduce(0, +)
        var acc = 0.0, out: [(NSRange, Double)] = []
        for (i, t) in toks.enumerated() { out.append((t.range, total > 0 ? acc / total : 0)); acc += ws[i] }
        return out
    }
}
#endif
