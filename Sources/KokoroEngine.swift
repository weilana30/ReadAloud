#if KOKORO
import Foundation

/// On-device Kokoro-82M text-to-speech (sherpa-onnx, fp32 or int8 model, CPU). Synthesis runs one sentence per call on a single serial
/// background queue; results are delivered on the main thread and dropped when `cancelAll()` has been called since submission.
final class KokoroEngine {
    static let shared = KokoroEngine()
    static let sampleRate = 24000
    /// Speaker ids inside voices.bin.
    static let voices: [(id: Int, name: String)] = [(3, "Heart"), (26, "George")]   // af_heart, bm_george (v1.0 multi-lang voice order)

    /// Bundled model file: the full-precision model.onnx when present (clearly less hiss than int8, and faster on Apple silicon), else the int8 one.
    static var modelFile: String? {
        guard let d = Bundle.main.resourceURL?.appendingPathComponent("kokoro").path else { return nil }
        return ["model.onnx", "model.int8.onnx"].first { FileManager.default.fileExists(atPath: d + "/" + $0) }
    }
    static var modelDir: String? { modelFile == nil ? nil : Bundle.main.resourceURL?.appendingPathComponent("kokoro").path }
    static var isAvailable: Bool { modelDir != nil }
    static func sid(of voiceID: String) -> Int? { voiceID.hasPrefix("kokoro:") ? Int(voiceID.dropFirst(7)) : nil }

    /// Seconds without use before the model is released (~700 MB with the fp32 model). READALOUD_KOKORO_IDLE overrides it (test hook).
    private let idleLimit = Double(ProcessInfo.processInfo.environment["READALOUD_KOKORO_IDLE"] ?? "") ?? 600
    private let queue = DispatchQueue(label: "readaloud.kokoro", qos: .userInitiated)
    private let lock = NSLock()
    private var token = 0
    private var inFlight = 0
    private var lastUse = Date()
    private var tts: OpaquePointer?          // queue-confined
    private var loaded = false               // mirrors `tts != nil` for main-thread reads
    private var idleTimer: Timer?

    /// True until the model has been loaded once (the first request then takes several seconds longer).
    var needsLoad: Bool { lock.lock(); defer { lock.unlock() }; return !loaded }

    private func currentToken() -> Int { lock.lock(); defer { lock.unlock() }; return token }

    private var specToken = 0
    private var jobs: [Job] = []
    private struct Job {
        let text: String; let sid: Int; let urgent: Bool; let speculative: Bool; let token: Int; let spec: Int
        let completion: ([Float]?) -> Void
    }

    /// Drops every queued job and aborts the one being generated; their completions never run. Speculative jobs survive (see cancelSpeculative).
    func cancelAll() { lock.lock(); token += 1; lock.unlock() }

    /// Drops speculative (pre-synthesis) jobs only.
    func cancelSpeculative() { lock.lock(); specToken += 1; lock.unlock() }

    /// Snapshot for logging: jobs waiting plus the one running.
    var load: (pending: Int, running: Int) { lock.lock(); defer { lock.unlock() }; return (jobs.count, inFlight - jobs.count) }

    private func alive(_ j: Job) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return j.speculative ? j.spec == specToken : j.token == token
    }

    /// Called while audio is playing so the idle clock does not run during reading.
    func touch() { lock.lock(); lastUse = Date(); lock.unlock(); startIdleTimer() }

    /// Starts loading the model in the background (no-op if loaded) and resets the idle clock.
    func preload() { touch(); queue.async { _ = self.ensureLoaded() } }

    /// Synthesizes one piece of text at speed 1.0 (playback speed is applied by the player). `completion` runs on the main thread
    /// with 24 kHz mono samples, or not at all when cancelled or failed (failure logs and calls with nil).
    /// Urgent jobs run before non-urgent ones (FIFO within each class); speculative jobs are only cancelled by cancelSpeculative().
    func synthesize(text: String, sid: Int, urgent: Bool = true, speculative: Bool = false, completion: @escaping ([Float]?) -> Void) {
        lock.lock(); inFlight += 1; lastUse = Date()
        jobs.append(Job(text: text, sid: sid, urgent: urgent, speculative: speculative, token: token, spec: specToken, completion: completion))
        lock.unlock()
        startIdleTimer()
        queue.async { self.runNext() }
    }

    private func runNext() {
        lock.lock()
        guard !jobs.isEmpty else { lock.unlock(); return }
        let job = jobs.remove(at: jobs.firstIndex { $0.urgent } ?? 0)
        lock.unlock()
        var out: [Float]?
        if alive(job) { out = generate(text: job.text, sid: job.sid, alive: { self.alive(job) }) }
        lock.lock(); inFlight -= 1; lastUse = Date(); lock.unlock()
        DispatchQueue.main.async { if self.alive(job) { job.completion(out) } }
    }

    // MARK: Queue-confined work

    private func ensureLoaded() -> OpaquePointer? {
        if let tts { return tts }
        guard let dir = Self.modelDir else { return nil }
        let t0 = Date()
        let strs = [dir + "/" + (Self.modelFile ?? "model.int8.onnx"), dir + "/voices.bin", dir + "/tokens.txt", dir + "/espeak-ng-data", "en-us", "cpu"]
            .map { (s: String) -> UnsafeMutablePointer<CChar> in strdup(s)! }
        defer { strs.forEach { free($0) } }
        var cfg = SherpaOnnxOfflineTtsConfig()
        cfg.model.kokoro.model = UnsafePointer(strs[0]); cfg.model.kokoro.voices = UnsafePointer(strs[1])
        cfg.model.kokoro.tokens = UnsafePointer(strs[2]); cfg.model.kokoro.data_dir = UnsafePointer(strs[3])
        cfg.model.kokoro.lang = UnsafePointer(strs[4])
        cfg.model.kokoro.length_scale = 1.0
        cfg.model.num_threads = 4
        cfg.model.provider = UnsafePointer(strs[5])      // CoreML hangs on this model
        cfg.max_num_sentences = 1
        guard let p = SherpaOnnxCreateOfflineTts(&cfg) else { appLog("kokoro: model load FAILED"); return nil }
        tts = p
        lock.lock(); loaded = true; lastUse = Date(); lock.unlock()
        appLog(String(format: "kokoro: model %@ loaded in %.2fs", Self.modelFile ?? "?", Date().timeIntervalSince(t0)))
        return p
    }

    private final class Ctx { let alive: () -> Bool; init(_ a: @escaping () -> Bool) { alive = a } }

    private func generate(text: String, sid: Int, alive: @escaping () -> Bool) -> [Float]? {
        guard let tts = ensureLoaded() else { return nil }
        guard alive() else { return nil }
        var g = SherpaOnnxGenerationConfig()
        g.sid = Int32(sid); g.speed = 1.0; g.silence_scale = 0.2
        let ctx = Ctx(alive)
        let cb: SherpaOnnxGeneratedAudioProgressCallbackWithArg = { _, _, _, arg in
            let c = Unmanaged<Ctx>.fromOpaque(arg!).takeUnretainedValue()
            return c.alive() ? 1 : 0     // 0 aborts generation
        }
        let t0 = Date()
        let au = withExtendedLifetime(ctx) { SherpaOnnxOfflineTtsGenerateWithConfig(tts, text, &g, cb, Unmanaged.passUnretained(ctx).toOpaque()) }
        guard let au else { return nil }
        defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(au) }
        let n = Int(au.pointee.n)
        guard alive() else { return nil }
        let samples = n > 0 ? Array(UnsafeBufferPointer(start: au.pointee.samples, count: n)) : []
        appLog(String(format: "kokoro: synthesized %d chars -> %.2fs audio in %.2fs", text.count, Double(n) / Double(Self.sampleRate), Date().timeIntervalSince(t0)))
        return samples
    }

    // MARK: Idle release

    private func startIdleTimer() {
        DispatchQueue.main.async {
            guard self.idleTimer == nil else { return }
            self.idleTimer = Timer.scheduledTimer(withTimeInterval: min(30, max(1, self.idleLimit / 4)), repeats: true) { [weak self] _ in self?.checkIdle() }
        }
    }

    private func checkIdle() {
        lock.lock(); let idle = Date().timeIntervalSince(lastUse), busy = inFlight > 0, isLoaded = loaded; lock.unlock()
        guard isLoaded, !busy, idle > idleLimit else { return }
        queue.async {
            self.lock.lock(); let again = self.inFlight > 0 || Date().timeIntervalSince(self.lastUse) <= self.idleLimit; self.lock.unlock()
            guard !again, let t = self.tts else { return }
            SherpaOnnxDestroyOfflineTts(t); self.tts = nil
            self.lock.lock(); self.loaded = false; self.lock.unlock()
            appLog("kokoro: model released after \(Int(idle)) s idle")
        }
        DispatchQueue.main.async { self.idleTimer?.invalidate(); self.idleTimer = nil }
    }
}
#endif
