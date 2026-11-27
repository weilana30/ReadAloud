import Foundation
import AppKit

// Client for helper/tts_helper.py: a long-running Python child process that runs Qwen3-TTS 0.6B and Phonon 31M
// (mlx-audio on MLX). Owned by MLXManager; MLXPlayer plays the audio.
//
// Packaging: scripts/build.sh copies helper/tts_helper.py into Contents/Resources
//   (the client looks for Bundle.main "tts_helper.py", then ~/ReadAloud/helper/tts_helper.py).
//   * the Python venv is NOT bundled (venvs are not relocatable and are ~600 MB): it lives at
//     ~/ReadAloud/Vendor/mlx-venv, created by scripts/setup-mlx.sh. Override with MLXVoiceClient.venvRoot
//     or the READALOUD_MLX_VENV environment variable.
//
// Wire protocol: see the docstring at the top of helper/tts_helper.py. Requests are JSON lines on the helper's stdin;
// responses are a JSON header line on stdout, optionally followed by `bytes` of raw little-endian float32 mono PCM.

enum MLXEngine: String, CaseIterable {
    case qwen3
    case phonon
}

/// Timing summary delivered with `onDone`.
struct MLXSpeakResult {
    var totalMs: Int
    var firstAudioMs: Int
    var totalSamples: Int
    var sampleRate: Int
    var cancelled: Bool
}

final class MLXVoiceClient: @unchecked Sendable {
    // MARK: Configuration

    /// Root of the MLX venv. Resolved from READALOUD_MLX_VENV, else ~/ReadAloud/Vendor/mlx-venv.
    static var venvRoot: URL = {
        if let p = ProcessInfo.processInfo.environment["READALOUD_MLX_VENV"], !p.isEmpty { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("ReadAloud/Vendor/mlx-venv")
    }()

    static var pythonURL: URL { venvRoot.appendingPathComponent("bin/python") }

    static var helperScriptURL: URL? {
        if let u = Bundle.main.url(forResource: "tts_helper", withExtension: "py") { return u }
        let dev = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("ReadAloud/helper/tts_helper.py")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    /// True when the venv and helper script exist (run scripts/setup-mlx.sh otherwise).
    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: pythonURL.path) && helperScriptURL != nil
    }

    // MARK: Callbacks (delivered on `callbackQueue`, main by default)

    /// A chunk of mono float32 PCM for request `id`; `sampleOffset` is the number of samples of that request sent before this chunk.
    var onChunk: ((_ id: Int, _ samples: [Float], _ sampleOffset: Int, _ sampleRate: Int) -> Void)?
    var onDone: ((_ id: Int, _ result: MLXSpeakResult) -> Void)?
    /// `id` is nil for errors not tied to a request (helper crash with nothing pending, launch failure).
    var onError: ((_ id: Int?, _ message: String) -> Void)?
    var onLog: ((String) -> Void)?
    /// Called when an engine finished loading (`ms` is 0 if it was already loaded).
    var onLoaded: ((_ engine: MLXEngine, _ ms: Int) -> Void)?

    /// Asked after an unexpected exit: false = stay down until the next speak/preload relaunches the helper lazily.
    var restartAfterCrash: () -> Bool = { true }
    let callbackQueue: DispatchQueue
    let idleSeconds: Int

    // MARK: State

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "MLXVoiceClient.write")
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var generation = 0            // identifies the current process; stale readers are ignored
    private var pending = Set<Int>()      // speak ids awaiting done/cancelled/error
    private var preloaded = Set<MLXEngine>()
    private var intentionalStop = false
    private var recentCrashes: [Date] = []

    init(idleSeconds: Int = 300, callbackQueue: DispatchQueue = .main) {
        self.idleSeconds = idleSeconds
        self.callbackQueue = callbackQueue
    }

    deinit { shutdown() }

    var pid: Int32? { lock.lock(); defer { lock.unlock() }; return process?.isRunning == true ? process?.processIdentifier : nil }

    // MARK: Public API

    /// Starts the helper if needed and loads `engine` (lazy-load is automatic on first speak; this just hides the cold start).
    func preload(engine: MLXEngine) {
        lock.lock(); preloaded.insert(engine); lock.unlock()
        send(["cmd": "load", "engine": engine.rawValue])
    }

    /// Speaks a whole paragraph. Audio arrives through onChunk as soon as the model produces it.
    func speak(id: Int, engine: MLXEngine, voice: String, text: String, speed: Double = 1.0) {
        lock.lock(); pending.insert(id); preloaded.insert(engine); lock.unlock()
        send(["cmd": "speak", "id": id, "engine": engine.rawValue, "voice": voice, "text": text, "speed": speed], speakID: id)
    }

    /// Stops generating for `id`; onDone fires with `cancelled == true` shortly after.
    func cancel(id: Int) {
        send(["cmd": "cancel", "id": id], startIfNeeded: false)
    }

    func unload(engine: MLXEngine) {
        lock.lock(); preloaded.remove(engine); lock.unlock()
        send(["cmd": "unload", "engine": engine.rawValue], startIfNeeded: false)
    }

    /// Asks the helper to exit (also happens automatically when this process dies, since stdin closes).
    func shutdown() {
        lock.lock()
        intentionalStop = true
        let p = process, h = stdinHandle
        process = nil; stdinHandle = nil; pending.removeAll()
        lock.unlock()
        if let h = h {
            try? h.write(contentsOf: Data("{\"cmd\":\"quit\"}\n".utf8))
            try? h.close()
        }
        if let p = p, p.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
        }
    }

    // MARK: Process management

    private func ensureStarted() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let p = process, p.isRunning, stdinHandle != nil { return true }
        guard let script = Self.helperScriptURL, FileManager.default.isExecutableFile(atPath: Self.pythonURL.path) else {
            deliverError(nil, "MLX voice helper not installed (run scripts/setup-mlx.sh)")
            return false
        }
        // Crash-loop guard: at most 3 launches per 60 s.
        recentCrashes.removeAll { Date().timeIntervalSince($0) > 60 }
        if recentCrashes.count >= 3 {
            deliverError(nil, "MLX voice helper keeps crashing; giving up for now")
            return false
        }

        let p = Process()
        p.executableURL = Self.pythonURL
        // Not -I (it would ignore the PYTHON* variables below); PYTHONSAFEPATH keeps the script directory off sys.path
        // and the helper drops ''/'.' itself.
        p.arguments = [script.path, "--idle-seconds", String(idleSeconds)]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONSAFEPATH"] = "1"
        env["HF_HUB_OFFLINE"] = "1"          // models are pre-downloaded by scripts/setup-mlx.sh
        env["TOKENIZERS_PARALLELISM"] = "false"
        p.environment = env
        p.currentDirectoryURL = FileManager.default.temporaryDirectory

        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        generation += 1
        let gen = generation
        intentionalStop = false
        p.terminationHandler = { [weak self] proc in self?.processExited(generation: gen, status: proc.terminationStatus) }
        do { try p.run() } catch {
            deliverError(nil, "could not launch MLX helper: \(error.localizedDescription)")
            return false
        }
        process = p
        stdinHandle = inPipe.fileHandleForWriting
        recentCrashes.append(Date())

        let outH = outPipe.fileHandleForReading, errH = errPipe.fileHandleForReading
        Thread.detachNewThread { [weak self] in self?.readStdout(outH, generation: gen) }
        Thread.detachNewThread { [weak self] in self?.readStderr(errH) }
        log("helper started (pid \(p.processIdentifier))")
        return true
    }

    private func processExited(generation gen: Int, status: Int32) {
        lock.lock()
        guard gen == generation else { lock.unlock(); return }
        let wasIntentional = intentionalStop
        let failed = pending.sorted()
        pending.removeAll()
        process = nil; stdinHandle = nil
        let engines = Array(preloaded)
        lock.unlock()
        if wasIntentional { return }
        log("helper exited unexpectedly (status \(status))")
        for id in failed { deliverError(id, "MLX voice helper crashed (status \(status))") }
        if failed.isEmpty { deliverError(nil, "MLX voice helper exited (status \(status))") }
        // Restart-on-crash: bring it back and reload whatever was loaded, so the next speak is fast.
        callbackQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.restartAfterCrash() else { return }
            for e in engines { self.send(["cmd": "load", "engine": e.rawValue]) }
        }
    }

    // MARK: Sending

    private func send(_ obj: [String: Any], speakID: Int? = nil, startIfNeeded: Bool = true) {
        if startIfNeeded {
            guard ensureStarted() else {
                if let id = speakID { lock.lock(); pending.remove(id); lock.unlock() }
                return
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var line = data; line.append(0x0A)
        writeQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); let h = self.stdinHandle; self.lock.unlock()
            guard let h = h else {
                if let id = speakID { self.failPending(id, "helper not running") }
                return
            }
            do { try h.write(contentsOf: line) } catch {
                if let id = speakID { self.failPending(id, "write to helper failed: \(error.localizedDescription)") }
            }
        }
    }

    private func failPending(_ id: Int, _ msg: String) {
        lock.lock(); let had = pending.remove(id) != nil; lock.unlock()
        if had { deliverError(id, msg) }
    }

    // MARK: Reading

    private func readStderr(_ h: FileHandle) {
        var buf = Data()
        while true {
            let chunk = h.availableData  // returns what is available (read(upToCount:) would wait for the full count); empty at EOF
            if chunk.isEmpty { break }
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
                buf.removeSubrange(buf.startIndex...nl)
                if !line.isEmpty { log("helper: " + line) }
            }
        }
    }

    private func readStdout(_ h: FileHandle, generation gen: Int) {
        var buf = Data()
        // Read until `count` bytes are buffered (or EOF -> false).
        func fill(_ count: Int) -> Bool {
            while buf.count < count {
                let chunk = h.availableData
                if chunk.isEmpty { return false }
                buf.append(chunk)
            }
            return true
        }
        while true {
            // Header line.
            var nl = buf.firstIndex(of: 0x0A)
            while nl == nil {
                let chunk = h.availableData
                if chunk.isEmpty { return }
                buf.append(chunk)
                nl = buf.firstIndex(of: 0x0A)
            }
            let headerData = buf[buf.startIndex..<nl!]
            buf.removeSubrange(buf.startIndex...nl!)
            guard let hdr = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] else {
                log("unparseable header from helper"); continue
            }
            var samples: [Float] = []
            if let nbytes = hdr["bytes"] as? Int, nbytes > 0 {
                guard fill(nbytes) else { return }
                let payload = buf.prefix(nbytes)
                samples = payload.withUnsafeBytes { raw -> [Float] in
                    let n = nbytes / MemoryLayout<Float>.size
                    return [Float](unsafeUninitializedCapacity: n) { dst, count in
                        raw.copyBytes(to: UnsafeMutableRawBufferPointer(start: dst.baseAddress, count: n * 4))  // float32 LE == native on arm64
                        count = n
                    }
                }
                buf.removeSubrange(buf.startIndex..<buf.startIndex + nbytes)
            }
            lock.lock(); let current = (gen == generation); lock.unlock()
            if current { handle(header: hdr, samples: samples) }
        }
    }

    private func handle(header h: [String: Any], samples: [Float]) {
        let id = h["id"] as? Int
        if let err = h["error"] as? String {
            if let id = id { lock.lock(); pending.remove(id); lock.unlock() }
            deliverError(id, err)
            return
        }
        guard let id = id else {
            if (h["cmd"] as? String) == "load", (h["ok"] as? Bool) == true,
               let e = (h["engine"] as? String).flatMap(MLXEngine.init(rawValue:)) {
                let ms = h["ms"] as? Int ?? 0
                callbackQueue.async { [weak self] in self?.onLoaded?(e, ms) }
            }
            return
        }
        let sr = h["sample_rate"] as? Int ?? 24000
        if h["chunk"] != nil {
            let offset = h["offset"] as? Int ?? 0
            callbackQueue.async { [weak self] in self?.onChunk?(id, samples, offset, sr) }
        } else if (h["done"] as? Bool) == true || (h["cancelled"] as? Bool) == true {
            lock.lock(); pending.remove(id); lock.unlock()
            let r = MLXSpeakResult(totalMs: h["ms"] as? Int ?? 0, firstAudioMs: h["first_ms"] as? Int ?? 0,
                                   totalSamples: h["samples"] as? Int ?? 0, sampleRate: sr,
                                   cancelled: (h["cancelled"] as? Bool) == true)
            callbackQueue.async { [weak self] in self?.onDone?(id, r) }
        }
    }

    // MARK: Helpers

    private func deliverError(_ id: Int?, _ msg: String) {
        log("error\(id.map { " (id \($0))" } ?? ""): \(msg)")
        callbackQueue.async { [weak self] in self?.onError?(id, msg) }
    }

    private func log(_ s: String) {
        NSLog("[MLXVoice] %@", s)
        if let f = onLog { callbackQueue.async { f(s) } }
    }
}
