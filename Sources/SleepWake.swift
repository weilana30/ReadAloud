import AppKit

/// Sleep/wake/lock handling: on sleep pause reading cleanly (position kept); on wake rebuild what the system may have killed
/// (audio engines, MLX helper, global hotkeys, click event tap) so play resumes from the same sentence.
final class SleepWake {
    static let shared = SleepWake()
    private weak var speaker: Speaker?
    private var simulated = false
    private var lastWake = Date.distantPast

    func attach(speaker: Speaker) {
        self.speaker = speaker
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.sleep("willSleep") }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.wake("didWake") }
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.sleep("screensDidSleep") }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.wake("screensDidWake") }
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.sleep("screenIsLocked") }
        dn.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.wake("screenIsUnlocked") }
    }

    private func sleep(_ why: String) {
        guard let s = speaker else { return }
        appLog("sleep/wake: \(why): speaking=\(s.isSpeaking) paused=\(s.isPaused) sentence=\(s.currentIndex + 1)/\(s.sentenceCount)")
        if s.isSpeaking && !s.isPaused { s.pause(); appLog("sleep/wake: paused reading at sentence \(s.currentIndex + 1)") }
    }

    private func wake(_ why: String) {
        guard let s = speaker else { return }
        appLog("sleep/wake: \(why)")
        // A wake usually brings several notifications in a row; the delay lets audio routes settle, and duplicates collapse.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastWake) > 2 else { return }
            self.lastWake = Date()
            appLog("sleep/wake: recovering (\(why))")
            s.recoverAfterWake(simulateDeath: self.simulated)
            HotKeys.shared.reregister()
            ClickJump.shared.recover()
            appLog("sleep/wake: recovery done (reader target=\(Reader.shared.hasTarget) speaker=\(s.status))")
            self.simulated = false
        }
    }

    /// Debug: same notifications as a real sleep, plus the real effects (audio engine stopped, MLX helper killed).
    func simulate() {
        appLog("sleep/wake: SIMULATE sleep")
        let ws = NSWorkspace.shared.notificationCenter
        ws.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        if let pid = MLXManager.shared.helperPID { appLog("sleep/wake: simulate kill -9 helper \(pid)"); kill(pid, SIGKILL) }
        simulated = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            appLog("sleep/wake: SIMULATE wake")
            ws.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        }
    }
}
