import AppKit
import Combine
import Foundation
import IOKit.pwr_mgt

/// Holds power assertions (no idle system sleep, no idle display sleep) while audio is actively playing.
/// Lid-close sleep is intentionally not overridden.
final class KeepAwake: ObservableObject {
    static let shared = KeepAwake()
    private static let key = "keepAwakeWhileReading"
    private static let name = "Read Aloud is reading" as CFString

    @Published var enabled: Bool = (UserDefaults.standard.object(forKey: KeepAwake.key) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key); update() }
    }

    private var systemID = IOPMAssertionID(0)
    private var displayID = IOPMAssertionID(0)
    private var playing = false
    private var bag = Set<AnyCancellable>()

    func attach(_ speaker: Speaker) {
        Publishers.CombineLatest(speaker.$isSpeaking, speaker.$isPaused)
            .map { $0 && !$1 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.playing = $0; self?.update() }
            .store(in: &bag)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.playing = false; self?.update()
        }
    }

    private func update() {
        if enabled && playing {
            hold("PreventUserIdleSystemSleep", &systemID)
            hold("PreventUserIdleDisplaySleep", &displayID)
        } else {
            release(&systemID); release(&displayID)
        }
    }

    private func hold(_ type: String, _ id: inout IOPMAssertionID) {
        guard id == 0 else { return }
        IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), Self.name, &id)
    }

    private func release(_ id: inout IOPMAssertionID) {
        guard id != 0 else { return }
        IOPMAssertionRelease(id); id = 0
    }
}
