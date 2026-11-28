import AVFoundation

/// Plays Qwen3-TTS / Phonon speech (via MLXManager's helper) for Speaker's sentence queue. Unlike KokoroPlayer it synthesizes a whole
/// paragraph run (consecutive sentences of one paragraph, capped ~600 chars) per helper request for natural flow, streams the PCM chunks
/// gaplessly into AVAudioPlayerNode -> time-pitch (bypassed at 1.0x) -> high-shelf EQ, and prefetches the next runs while one plays.
/// The helper gives no timestamps: sentence boundaries inside a run are estimated from text weights and, once the run's audio is
/// complete, snapped to the nearest low-energy gaps (MLXTiming); words inside a sentence are character-weighted like Kokoro.
final class MLXPlayer {
    // Provided by Speaker.
    var count: () -> Int = { 0 }
    var text: (Int) -> String = { _ in "" }
    var paragraph: (Int) -> Int = { _ in 0 }
    var onSentence: (Int) -> Void = { _ in }
    var onWord: (Int, NSRange) -> Void = { _, _ in }
    var onFinished: () -> Void = {}
    var onPreparing: (Bool) -> Void = { _ in }
    var onEngineReset: () -> Void = {}
    var onFailure: (MLXEngine, String) -> Void = { _, _ in }

    private final class Run {
        let id: Int, first: Int, end: Int
        let text: String
        var words: [[(range: NSRange, from: Double)]]
        let cum: [Double]            // cumulative weight before each sentence (count + 1 entries)
        let pauses: [Double]         // trailing-punctuation pause weight per sentence
        var pcm: [Float] = [], chunks: [[Float]] = []
        var received = 0
        var start = -1               // player-clock sample of the run's first sample once scheduling began
        var starts: [Int], ends: [Int]
        var speechEnd = 0
        var done = false, finalized = false, trimmed = false
        var reported = 0
        let submitted = Date()
        var n: Int { end - first }
        init(id: Int, first: Int, end: Int, text: String, words: [[(range: NSRange, from: Double)]], cum: [Double], pauses: [Double]) {
            self.id = id; self.first = first; self.end = end; self.text = text; self.words = words; self.cum = cum; self.pauses = pauses
            starts = Array(repeating: 0, count: end - first); ends = starts
        }
    }

    private static var nextID = 1
    private static let trace = ProcessInfo.processInfo.environment["READALOUD_MLX_TRACE"] != nil
    private static let maxRunChars = 600, maxAhead = 3
    private let sr = 24000.0
    private let audio = AVAudioEngine(), node = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
    private let eq: AVAudioUnitEQ = {
        let e = AVAudioUnitEQ(numberOfBands: 1), b = e.bands[0]
        b.filterType = .highShelf; b.frequency = 9000; b.gain = -5; b.bypass = false
        return e
    }()
    private lazy var format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    private var wired = false
    private var timer: Timer?
    private var idlePause: DispatchWorkItem?
    private(set) var engine: MLXEngine = .qwen3
    private var voice = "ryan"
    private(set) var rate: Float = 1 { didSet { applyRate() } }
    private var running = false, paused = false
    private var runs: [Run] = []
    private var head = 0                  // run whose chunks are being scheduled
    private var nextRun = 0               // first run with unreported sentences
    private var nextIdx = 0               // next sentence index to submit
    private var cur: (run: Run, k: Int)?
    private var lastWord = -1
    private var timelineEnd = 0
    private var startedAt = Date(), gotAudio = false
    private var crashes = 0, lastCrash = Date.distantPast
    private var secPerUnit = 0.067        // seconds of speech per weight unit (learned)

    var isBusy: Bool { running }
    var isPlaying: Bool { running && !paused }

    init() {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            appLog("mlx: audio route changed, restarting playback")
            self.onEngineReset()
        }
    }

    // MARK: Transport

    func start(at index: Int, engine: MLXEngine, voice: String, rate: Double) {
        stop()
        self.engine = engine; self.voice = voice; self.rate = Float(rate)
        MLXManager.shared.player = self
        if !wired {
            audio.attach(node); audio.attach(pitch); audio.attach(eq)
            audio.connect(node, to: pitch, format: format)
            audio.connect(pitch, to: eq, format: format)
            audio.connect(eq, to: audio.mainMixerNode, format: format)
            wired = true
        }
        applyRate()
        idlePause?.cancel(); idlePause = nil
        do { if !audio.isRunning { try audio.start() } } catch { appLog("mlx: audio engine failed: \(error)") }
        node.play()
        running = true; paused = false; gotAudio = false; startedAt = Date()
        nextIdx = index
        if !MLXManager.shared.isLoaded(engine) { onPreparing(true) }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common); timer = t
        pump()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        guard running || !runs.isEmpty else { return }
        running = false; paused = false
        for r in runs where !r.done { MLXManager.shared.cancel(id: r.id) }
        node.stop()
        idlePause?.cancel()
        let w = DispatchWorkItem { [weak self] in if let self, !self.running, self.audio.isRunning { self.audio.pause() } }
        idlePause = w; DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: w)
        runs = []; head = 0; nextRun = 0; cur = nil; lastWord = -1; timelineEnd = 0
        onPreparing(false)
    }

    /// After wake (or any system-initiated audio stop): drop a dead engine so the next start() brings the hardware back up.
    func resetEngineAfterWake(simulateDeath: Bool = false) {
        let was = audio.isRunning
        if simulateDeath || !running { node.stop(); audio.stop() }
        appLog("mlx: engine after wake: running was \(was), now \(audio.isRunning)")
        idlePause?.cancel(); idlePause = nil
    }

    func pause() { guard running, !paused else { return }; paused = true; node.pause() }
    func resume() { guard running, paused else { return }; paused = false; node.play() }
    private func applyRate() { pitch.rate = rate; pitch.bypass = abs(rate - 1) < 0.001 }
    func setRate(_ r: Double) { rate = Float(r) }
    func queueGrew() { if running { pump() } }

    // MARK: Submission (the current run plus up to two prefetched)

    private func chars(_ i: Int) -> Int { Speaker.speakable(text(i)).utf16.count }

    private func pump() {
        guard running else { return }
        MLXManager.shared.touch()
        while nextIdx < count(), runs.count - nextRun < Self.maxAhead { submitRun() }
    }

    private func submitRun() {
        let i = nextIdx
        var end = i + 1, total = chars(i)
        while end < count(), paragraph(end) == paragraph(i), total + 1 + chars(end) <= Self.maxRunChars { total += 1 + chars(end); end += 1 }
        var parts: [String] = [], cum = [0.0], pauses: [Double] = [], words: [[(range: NSRange, from: Double)]] = []
        for k in i..<end {
            let t = Speaker.speakable(text(k))
            let speakable = t.contains { $0.isLetter || $0.isNumber }
            let tm = Speaker.timing(text(k))
            if speakable { parts.append(t) }
            cum.append(cum.last! + (speakable ? tm.total : 0)); pauses.append(speakable ? tm.pause : 0)
            words.append(tm.words)
        }
        let run = Run(id: Self.nextID, first: i, end: end, text: parts.joined(separator: " "), words: words, cum: cum, pauses: pauses)
        Self.nextID += 1
        runs.append(run); nextIdx = end
        appLog("mlx: request #\(run.id) sentences \(i + 1)\u{2013}\(end) (\(run.text.utf16.count) chars) \(engine.rawValue)/\(voice)")
        if run.text.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.chunk(id: run.id, samples: [Float](repeating: 0, count: Int(0.25 * 24000)), sampleRate: 24000); self?.finish(run) }
        } else { MLXManager.shared.speak(id: run.id, engine: engine, voice: voice, text: run.text) }
    }

    // MARK: Helper results (called by MLXManager on the main thread)

    func chunk(id: Int, samples: [Float], sampleRate: Int) {
        guard running, let r = runs.first(where: { $0.id == id }), !samples.isEmpty else { return }
        var s = samples
        if Self.trace { appLog(String(format: "mlx: chunk run #%d +%.2fs %d samples (%.2fs audio)", id, Date().timeIntervalSince(r.submitted), samples.count, Double(samples.count) / 24000)) }
        if sampleRate != 24000 { s = MLXTiming.resample(s, from: sampleRate, to: 24000) }
        if !r.trimmed {   // drop the model's leading silence (keep 30 ms)
            r.trimmed = true
            let lead = MLXTiming.leadingSilence(s) - 720
            if lead > 1200 { s.removeFirst(lead) }
        }
        r.received += s.count; r.pcm += s; r.chunks.append(s)
        layout(r)
        advanceHead()
    }

    func done(id: Int, result: MLXSpeakResult) {
        guard running, let r = runs.first(where: { $0.id == id }) else { return }
        if result.cancelled { return }
        appLog("mlx: run #\(id) done: first audio \(result.firstAudioMs) ms, total \(result.totalMs) ms, audio \(String(format: "%.1f", Double(result.totalSamples) / Double(max(1, result.sampleRate)))) s")
        finish(r)
    }

    private func finish(_ r: Run) { r.done = true; advanceHead() }

    func failed(id: Int, message: String) {
        guard running, runs.contains(where: { $0.id == id }) else { return }
        appLog("mlx: request #\(id) failed: \(message)")
        if message.contains("crash") {
            if Date().timeIntervalSince(lastCrash) < 3 { return }     // one crash fails every pending request
            lastCrash = Date(); crashes += 1
            if crashes < 2 {
                let pos = cur.map { $0.run.first + $0.k } ?? runs.first?.first ?? nextIdx
                appLog("mlx: helper crash #\(crashes); restarting from sentence \(pos + 1)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.onEngineReset() }
                return
            }
        }
        let e = engine
        stop(); onFailure(e, message)
    }

    // MARK: Scheduling

    private func advanceHead() {
        while head < runs.count {
            let r = runs[head]
            for c in r.chunks { schedule(r, c) }
            r.chunks = []
            guard r.done else { break }
            finalize(r); head += 1
        }
    }

    private func makeBuffer(_ samples: [Float], pad: Int = 0) -> AVAudioPCMBuffer? {
        let total = samples.count + pad
        guard total > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)) else { return nil }
        buf.frameLength = AVAudioFrameCount(total)
        let p = buf.floatChannelData![0]
        p.update(repeating: 0, count: total)
        samples.withUnsafeBufferPointer { if let b = $0.baseAddress { p.update(from: b, count: samples.count) } }
        return buf
    }

    private func schedule(_ r: Run, _ samples: [Float]) {
        guard let buf = makeBuffer(samples) else { return }
        let cur = currentPos(), start = max(timelineEnd, cur)
        if r.start < 0 {
            r.start = start
            if !gotAudio { gotAudio = true; appLog(String(format: "mlx: first audio %.2fs after start", Date().timeIntervalSince(startedAt))) }
            else { appLog(String(format: "mlx: gap before run #%d = %.2fs", r.id, Double(max(0, start - timelineEnd)) / sr / Double(rate))) }
            TL.audioReady(r.first)
        } else if start > timelineEnd {   // underrun: the rest of the run plays later than planned
            appLog(String(format: "mlx: underrun in run #%d (%.2fs late)", r.id, Double(start - timelineEnd) / sr)); r.start += start - timelineEnd
        }
        timelineEnd = start + samples.count
        node.scheduleBuffer(buf, completionHandler: nil)
    }

    private func finalize(_ r: Run) {
        r.finalized = true
        let est = r.starts
        let refined = MLXTiming.refine(r.pcm, cum: r.cum, pauses: r.pauses, secPerUnit: secPerUnit)
        r.starts = refined.starts; r.ends = refined.ends; r.speechEnd = refined.speechEnd
        if r.cum.last! > 0 { secPerUnit = 0.5 * secPerUnit + 0.5 * Double(refined.speechEnd) / 24000 / r.cum.last! }
        appLog("mlx: run #\(r.id) bounds est=\(est.map { String(format: "%.2f", Double($0) / 24000) }) refined=\(r.starts.map { String(format: "%.2f", Double($0) / 24000) }) speechEnd=\(String(format: "%.2f", Double(r.speechEnd) / 24000)) of \(String(format: "%.2f", Double(r.received) / 24000))s")
        if let d = ProcessInfo.processInfo.environment["READALOUD_MLX_DUMP"] {   // test hook: raw PCM + text per run
            r.pcm.withUnsafeBufferPointer { try? Data(buffer: $0).write(to: URL(fileURLWithPath: "\(d)/run\(r.id).f32")) }
            try? ((0..<r.n).map { "\(r.starts[$0]) \(r.ends[$0]) " + Speaker.speakable(text(r.first + $0)) }.joined(separator: "\n")).write(toFile: "\(d)/run\(r.id).txt", atomically: true, encoding: .utf8)
        }
        for k in 0..<r.n where r.ends[k] > r.starts[k] + 12000 && r.ends[k] <= r.pcm.count {
            // Re-anchor word times at the pauses actually heard in this sentence's audio.
            if let w = MLXTiming.refineWords(Array(r.pcm[r.starts[k]..<r.ends[k]]), sentence: text(r.first + k)) { r.words[k] = w }
        }
        r.pcm = []
        let gap = r.end >= count() ? 0.1 : (paragraph(r.end) != paragraph(r.end - 1) ? 0.25 : 0)
        if let b = makeBuffer([], pad: Int(gap * 24000)) { node.scheduleBuffer(b, completionHandler: nil); timelineEnd += Int(gap * 24000) }
        if runs.count > 8, nextRun > 2 { runs.removeFirst(); head -= 1; nextRun -= 1 }
    }

    /// Sentence boundaries from text weights while the run's audio is still arriving (speech length unknown: use the learned pace).
    private func layout(_ r: Run) {
        guard !r.finalized else { return }
        let w = r.cum.last!
        let total = w > 0 ? max(Int(w * secPerUnit * 24000), Int(Double(r.received) * 1.05) + 7200) : r.received
        for k in 0..<r.n {
            r.starts[k] = w > 0 ? Int(r.cum[k] / w * Double(total)) : 0
            r.ends[k] = k + 1 < r.n ? (w > 0 ? Int(r.cum[k + 1] / w * Double(total)) : 0) : total
        }
        r.speechEnd = total
    }

    // MARK: Progress

    private func currentPos() -> Int {
        guard let nt = node.lastRenderTime, let pt = node.playerTime(forNodeTime: nt) else { return 0 }
        return max(0, Int(pt.sampleTime))
    }

    private func wall(_ pos: Int) -> Date { Date().addingTimeInterval(Double(pos - currentPos()) / sr / Double(rate)) }

    private func tick() {
        guard running else { return }
        MLXManager.shared.touch()
        let pos = currentPos()
        if !gotAudio {
            let since = min(startedAt, MLXManager.shared.loadStart(engine) ?? startedAt)
            if Date().timeIntervalSince(since) > MLXManager.loadTimeout {
                let e = engine; stop(); onFailure(e, "no audio within \(Int(MLXManager.loadTimeout)) s"); return
            }
        }
        while nextRun < runs.count {
            let r = runs[nextRun]
            if r.reported >= r.n { nextRun += 1; continue }
            guard r.start >= 0, r.start + r.starts[r.reported] <= pos else { break }
            begin(r, r.reported); r.reported += 1
        }
        if let (r, k) = cur {
            let ws = r.words[k]
            if !ws.isEmpty {
                let s0 = r.start + r.starts[k], s1 = max(s0 + 1, r.start + r.ends[k])
                let frac = min(1, max(0, Double(pos - s0) / Double(s1 - s0)))
                var w = lastWord
                while w + 1 < ws.count, ws[w + 1].from <= frac { w += 1 }
                if pos >= s1 { w = ws.count - 1 }
                // The final sentence of a run still being synthesized has no known end: never announce its last word early.
                if !r.done && k == r.n - 1 { w = min(w, ws.count - 2) }
                emit(r, k, upTo: max(w, 0))
            }
        }
        if let r = runs.last(where: { $0.start >= 0 }) { TL.speechEnds(at: wall(r.start + r.speechEnd)) }
        pump()
        if nextIdx >= count(), !runs.isEmpty, runs.allSatisfy({ $0.finalized && $0.reported == $0.n }), pos >= timelineEnd {
            appLog("mlx: audio end")
            stop(); onFinished()
        }
    }

    private func begin(_ r: Run, _ k: Int) {
        if let (pr, pk) = cur, !pr.words[pk].isEmpty { emit(pr, pk, upTo: pr.words[pk].count - 1) }
        cur = (r, k); lastWord = -1
        onPreparing(false)
        TL.audioStart(r.first + k, at: wall(r.start + r.starts[k]))
        onSentence(r.first + k)
    }

    private func emit(_ r: Run, _ k: Int, upTo w: Int) {
        guard w > lastWord, w < r.words[k].count else { return }
        lastWord = w
        onWord(r.first + k, r.words[k][w].range)
    }
}
