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
        let len: Int              // speech samples (word estimates are normalised to this)
        let total: Int            // len + paragraph-end silence
        let words: [(range: NSRange, from: Double)]   // start fraction of each word within `len`
    }

    private static let sr = Double(KokoroEngine.sampleRate)
    private let audio = AVAudioEngine(), node = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    private var wired = false
    private var timer: Timer?
    private var gen = 0
    private var sid = 3
    private(set) var rate: Float = 1 { didSet { pitch.rate = rate } }
    private var running = false, paused = false
    private var entries: [Entry] = []
    private var reported = 0                  // entries whose sentence start has been announced
    private var lastWord = -1                 // last announced word index within entries[reported - 1]
    private var nextSynth = 0, inFlight: Int?
    private var firstIdx = 0
    private var timelineEnd = 0
    private var asked = false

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
            audio.attach(node); audio.attach(pitch)
            audio.connect(node, to: pitch, format: format)
            audio.connect(pitch, to: audio.mainMixerNode, format: format)
            wired = true
        }
        pitch.rate = self.rate
        do { if !audio.isRunning { try audio.start() } } catch { appLog("kokoro: audio engine failed: \(error)"); }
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
        if audio.isRunning { audio.pause() }
        entries = []; reported = 0; lastWord = -1; inFlight = nil; timelineEnd = 0
        onPreparing(false)
    }

    func pause() { guard running, !paused else { return }; paused = true; node.pause() }
    func resume() { guard running, paused else { return }; paused = false; node.play() }
    func setRate(_ r: Double) { rate = Float(r) }

    /// Speaker appended sentences: keep synthesizing.
    func queueGrew() { if running { pump() } }

    // MARK: Synthesis pump (at most ~2 paragraphs buffered ahead)

    private func pump() {
        guard running, inFlight == nil, nextSynth < count() else { return }
        let playing = reported > 0 ? entries[reported - 1].idx : firstIdx
        guard paragraph(nextSynth) <= paragraph(playing) + 1 else { return }
        let idx = nextSynth, g = gen, engine = KokoroEngine.shared
        inFlight = idx
        if engine.needsLoad && !asked { asked = true; onPreparing(true) }
        let t = Speaker.speakable(text(idx))
        let speakable = t.contains { $0.isLetter || $0.isNumber }
        let finish: ([Float]?) -> Void = { [weak self] samples in
            guard let self, g == self.gen, self.inFlight == idx else { return }
            self.inFlight = nil; self.nextSynth = idx + 1
            self.schedule(idx, samples ?? [])
            self.pump()
        }
        if speakable { engine.synthesize(text: t, sid: sid, completion: finish) } else { DispatchQueue.main.async { finish([]) } }
    }

    private func schedule(_ idx: Int, _ samples: [Float]) {
        let sr = Self.sr
        let len = samples.isEmpty ? Int(0.25 * sr) : samples.count
        let paraEnd = idx + 1 >= count() || paragraph(idx + 1) != paragraph(idx)
        let total = len + (paraEnd ? Int(0.3 * sr) : 0)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)) else { return }
        buf.frameLength = AVAudioFrameCount(total)
        let p = buf.floatChannelData![0]
        p.update(repeating: 0, count: total)
        samples.withUnsafeBufferPointer { if let b = $0.baseAddress { p.update(from: b, count: samples.count) } }
        let cur = currentPos()
        let start = max(timelineEnd, cur)
        if !entries.isEmpty {
            let gap = Double(max(0, start - timelineEnd)) / sr / Double(rate)
            appLog(String(format: "kokoro: gap before #%d = %.2fs", idx + 1, gap))
        }
        entries.append(Entry(idx: idx, start: start, len: len, total: total, words: Self.wordTimes(text(idx))))
        timelineEnd = start + total
        node.scheduleBuffer(buf, completionHandler: nil)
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
            stop(); onFinished()
        }
    }

    private func begin(_ k: Int) {
        if k > 0 { let prev = entries[k - 1]; if !prev.words.isEmpty { emit(prev, upTo: prev.words.count - 1) } }
        lastWord = -1
        onPreparing(false)
        appLog(String(format: "kokoro: sentence start t=%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))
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
