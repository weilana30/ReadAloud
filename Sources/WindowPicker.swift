import AppKit
import CoreGraphics

/// A window the user chose to read. Shared contract between the picker and Reader.
struct PickedWindow: Codable, Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleID: String?
    let title: String?
    let frame: CGRect
}

/// Stub: replaced by the real grid + click-to-pick implementation (M4b). Keep these signatures.
final class WindowPicker {
    static let shared = WindowPicker()

    /// Shows the picker; calls completion on the main thread with the chosen window, or nil if cancelled.
    func present(completion: @escaping (PickedWindow?) -> Void) {
        completion(nil)
    }

    /// The last window picked for this app, if it is still on screen (windowID/frame refreshed).
    func lastPicked(bundleID: String) -> PickedWindow? {
        nil
    }
}
