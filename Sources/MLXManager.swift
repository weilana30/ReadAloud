import AppKit

/// Owns the single MLXVoiceClient (helper process) for the app: lazy launch, per-engine load state, preload with a 15 s watchdog,
/// idle unload (default 5 minutes without reading; READALOUD_MLX_IDLE seconds overrides it for testing) and shutdown at quit.
/// Main-thread only. Routes helper callbacks to the one active MLXPlayer and reports engine failures to Speaker.
final class MLXManager {
    static let shared = MLXManager()
    static let loadTimeout: TimeInterval = 15
    static var idleLimit: Double { Double(ProcessInfo.processInfo.environment["READALOUD_MLX_IDLE"] ?? "") ?? 300 }

    /// Speaker/player hooks.
    var onPreparing: (Bool) -> Void = { _ in }
    var onFailure: (MLXEngine, String) -> Void = { _, _ in }
    weak var player: MLXPlayer?

    private(set) var loaded = Set<MLXEngine>()
    private var loading: [MLXEngine: Date] = [:]
    private var lastUse = Date()
    private var idleTimer: Timer?
    private lazy var client: MLXVoiceClient = {
        let c = MLXVoiceClient(idleSeconds: Int(Self.idleLimit))
        c.onChunk = { [weak self] id, s, off, sr in
            if let e = self?.player?.engine { self?.loaded.insert(e) }     // audio is flowing, so the engine is loaded (speak triggers lazy loads)
            self?.player?.chunk(id: id, samples: s, sampleRate: sr)
        }
        c.onDone = { [weak self] id, r in self?.player?.done(id: id, result: r) }
        c.onError = { [weak self] id, msg in self?.handleError(id, msg) }
        c.restartAfterCrash = { [weak self] in self?.player?.isBusy == true }
        c.onLog = { s in appLog("mlx: \(s)") }
        c.onLoaded = { [weak self] e, ms in self?.didLoad(e, ms: ms) }
        return c
    }()

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.client.shutdown()
        }
    }

    var helperPID: Int32? { client.pid }

    func isLoaded(_ e: MLXEngine) -> Bool { loaded.contains(e) }
    func loadStart(_ e: MLXEngine) -> Date? { loading[e] }

    func touch() { lastUse = Date() }

    /// Starts the helper (if needed) and loads the engine in the background; shows "Preparing voice…" until done.
    func preload(_ e: MLXEngine) {
        touch(); startIdleTimer()
        guard !loaded.contains(e), loading[e] == nil else { return }
        loading[e] = Date()
        appLog("mlx: preload \(e.rawValue)")
        onPreparing(true)
        client.preload(engine: e)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.loadTimeout) { [weak self] in
            guard let self, let t = self.loading[e], Date().timeIntervalSince(t) >= Self.loadTimeout - 0.5 else { return }
            self.loading[e] = nil
            self.fail(e, "load timed out after \(Int(Self.loadTimeout)) s")
        }
    }

    func speak(id: Int, engine: MLXEngine, voice: String, text: String) {
        touch(); startIdleTimer()
        client.speak(id: id, engine: engine, voice: voice, text: text)
    }

    /// After wake: the helper may be suspended/killed or its pipe broken. Kill it and forget loaded state; the next speak/preload relaunches it lazily.
    func recycleHelper() {
        let pid = client.pid
        client.shutdown(); loaded = []; loading = [:]; onPreparing(false)
        idleTimer?.invalidate(); idleTimer = nil
        appLog("mlx: helper recycled after wake (old pid \(pid.map(String.init) ?? "none"))")
    }

    func cancel(id: Int) { client.cancel(id: id) }

    private func didLoad(_ e: MLXEngine, ms: Int) {
        let t = loading.removeValue(forKey: e)
        loaded.insert(e); touch()
        if ms > 0 { appLog(String(format: "mlx: %@ loaded (helper %d ms, %.2fs since request)", e.rawValue, ms, t.map { Date().timeIntervalSince($0) } ?? 0)) }
        if loading.isEmpty { onPreparing(false) }
    }

    private func handleError(_ id: Int?, _ msg: String) {
        if let id {
            if msg.contains("crash") { loaded = []; loading = [:] }
            player?.failed(id: id, message: msg); return
        }
        // Not tied to a request: launch failure, helper exit, or a failed load.
        let crashed = msg.contains("exited") || msg.contains("crash")
        if crashed { loaded = []; loading = [:] }
        let e = loading.keys.first ?? player?.engine ?? .qwen3
        loading = [:]
        if crashed && player?.isBusy == true { return }   // the player restarts its request itself
        fail(e, msg)
    }

    private func fail(_ e: MLXEngine, _ msg: String) {
        appLog("mlx: engine \(e.rawValue) failed: \(msg)")
        onPreparing(false)
        onFailure(e, msg)
    }

    // MARK: Idle unload

    private func startIdleTimer() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: min(15, max(1, Self.idleLimit / 4)), repeats: true) { [weak self] _ in self?.checkIdle() }
    }

    private func checkIdle() {
        if player?.isPlaying == true { touch(); return }
        guard Date().timeIntervalSince(lastUse) > Self.idleLimit else { return }
        for e in loaded { appLog("mlx: unloading \(e.rawValue) after \(Int(Self.idleLimit)) s without reading"); client.unload(engine: e) }
        loaded = []
        client.shutdown()      // the idle helper alone still holds ~200 MB; it is relaunched lazily by the next preload/speak
        idleTimer?.invalidate(); idleTimer = nil
    }
}
