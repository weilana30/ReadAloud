import AppKit
import ApplicationServices

/// Watches for ⌥-clicks. Uses a session event tap so a click on a mapped word can be swallowed;
/// falls back to a passive global monitor when the tap cannot be created.
final class ClickJump {
    static let shared = ClickJump()
    private var tap: CFMachPort?
    private var monitor: Any?
    fileprivate var swallowUp = false
    private var started = false

    func start() {
        guard !started, AXTextSource.isTrusted(prompt: false) else { return }
        started = true
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        if let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                     callback: clickTapCallback, userInfo: Unmanaged.passUnretained(self).toOpaque()) {
            tap = t
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
            appLog("click-jump: event tap active enabled=\(CGEvent.tapIsEnabled(tap: t)) listen=\(CGPreflightListenEventAccess()) post=\(CGPreflightPostEventAccess())")
        } else {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { e in
                guard e.modifierFlags.contains(.option), e.modifierFlags.intersection([.command, .control]).isEmpty,
                      let loc = e.cgEvent?.location else { return }
                _ = Reader.shared.optionClick(at: loc)
            }
            appLog("click-jump: event tap unavailable, using global monitor (clicks are not swallowed)")
        }
    }

    fileprivate func reenable() { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } }
}

private func clickTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    let me = Unmanaged<ClickJump>.fromOpaque(info).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput: me.reenable()
    case .leftMouseDown:
        let f = event.flags
        guard f.contains(.maskAlternate), f.intersection([.maskCommand, .maskControl]).isEmpty else { break }
        if Reader.shared.optionClick(at: event.location) { me.swallowUp = true; return nil }
    case .leftMouseUp:
        if me.swallowUp { me.swallowUp = false; return nil }
    default: break
    }
    return Unmanaged.passUnretained(event)
}
