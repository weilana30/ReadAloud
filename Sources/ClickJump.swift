import AppKit
import ApplicationServices
import Combine

/// Watches for ⌥-clicks, and for plain clicks while "Click to jump" mode is on. Uses a session event tap so a click on a
/// mapped word can be swallowed; falls back to a passive global monitor when the tap cannot be created.
final class ClickJump: ObservableObject {
    static let shared = ClickJump()
    /// "Click to jump" mode (popover toggle): a plain click on a word in the window being read jumps there. Not persisted.
    @Published var mode = false {
        didSet {
            guard mode != oldValue else { return }
            if mode { start() }
            appLog("click-to-jump mode = \(mode ? "on" : "off")")
        }
    }
    private var bag = Set<AnyCancellable>()

    /// The mode turns itself off once reading has stopped (a pause keeps it).
    func attach(speaker: Speaker) {
        speaker.$isSpeaking.combineLatest(speaker.$isPaused).map { $0 || $1 }.removeDuplicates()
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] active in if !active, self?.mode == true { self?.mode = false } }.store(in: &bag)
    }

    private var tap: CFMachPort?
    private var monitor: Any?
    fileprivate var swallowUp = false
    private var started = false

    func start() {
        guard !started, AXTextSource.isTrusted(prompt: false) else { return }
        started = true
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)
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

    /// After wake/unlock: re-enable the event tap, or rebuild it if the system invalidated it.
    func recover() {
        guard let t = tap else { appLog("click-jump: wake: no tap (started=\(started))"); return }
        CGEvent.tapEnable(tap: t, enable: true)
        if CGEvent.tapIsEnabled(tap: t) && CFMachPortIsValid(t) { appLog("click-jump: wake: tap re-enabled"); return }
        CFMachPortInvalidate(t); tap = nil; started = false; start()
        appLog("click-jump: wake: tap rebuilt")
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
        let option = f.contains(.maskAlternate) && f.intersection([.maskCommand, .maskControl]).isEmpty
        let plain = me.mode && f.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        guard option || plain else { break }
        if Reader.shared.optionClick(at: event.location, plain: !option) { me.swallowUp = true; return nil }
    case .leftMouseDragged:
        if me.swallowUp { return nil }
    case .leftMouseUp:
        if me.swallowUp { me.swallowUp = false; return nil }
    default: break
    }
    return Unmanaged.passUnretained(event)
}
