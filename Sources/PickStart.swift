import AppKit
import ApplicationServices
import SwiftUI

/// "Pick start point" mode, entered after a window was chosen in the picker: a pulsing accent outline around the window, a hint chip at its
/// bottom, and a tag that follows the pointer. A click on the window starts reading from that sentence (the click is swallowed), Return starts at
/// the top of the visible text, Esc (or a click elsewhere, or the window going away) cancels. Uses its own session event tap (the same kind
/// as ClickJump's) that exists only while the mode is on, so keystrokes are only inspected during it.
final class PickStart {
    static let shared = PickStart()
    fileprivate(set) var active = false

    private var target: ReadTarget?
    private var frame = CGRect.zero
    private var outline: NSPanel?
    private var tag: NSPanel?
    private var timer: Timer?
    private var monitors: [Any] = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    fileprivate var swallowUp = false
    fileprivate var swallowedKeys = Set<Int64>()
    private var missing = 0
    private var tapGen = 0
    static let pad: CGFloat = 8

    func begin(_ t: ReadTarget) {
        end(reason: nil)
        guard AXTextSource.isTrusted(prompt: false) else { appLog("pick-start: no Accessibility access; reading from the top"); Reader.shared.startPicked(t, at: nil); return }
        target = t; frame = Reader.currentWindow(t)?.frame ?? t.frame; active = true; missing = 0
        installTap()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let magicOK = MagicCleaner.available(for: t)
        MagicCleaner.shared.reset(for: t)
        let o = makePanel(size: appKitRect(frame.insetBy(dx: -Self.pad, dy: -Self.pad)).size, hosting: NSHostingView(rootView: PickOutlineView(reduceMotion: reduce, magicAvailable: magicOK, magic: MagicCleaner.shared)))
        let g = makePanel(size: CGSize(width: 190, height: 34), hosting: NSHostingView(rootView: PickTagView(reduceMotion: reduce)))
        outline = o; tag = g
        place(); o.orderFrontRegardless(); updateTag()
        appLog("pick-start: on for \(t.appName) '\(t.title ?? "")' window=\(t.windowID) outlineWindowNumber=\(o.windowNumber) tagWindowNumber=\(g.windowNumber) selection=\(selectionDescription())")
        if let d = Double(ProcessInfo.processInfo.environment["READALOUD_MAGIC_AUTOCLICK"] ?? "") {   // test hook: press the sparkles button after d seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { if self.active, MagicCleaner.shared.state == .idle { MagicCleaner.shared.start(t) } }
        }
        monitors = [NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in self?.updateTag() } as Any,
                    NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in self?.updateTag(); return e } as Any]
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.poll() }
    }

    /// Tears the mode down (overlays, monitors, timer). `reason` is logged for a cancel; the tap lingers briefly if a swallowed click/key still has its release pending.
    func end(reason: String?) {
        guard active || tap != nil else { return }
        if let reason, active { appLog("pick-start: cancelled (\(reason))") }
        active = false; target = nil
        MagicCleaner.shared.cancelRequest(quiet: true)
        if reason != nil { MagicCleaner.shared.disarm() }
        timer?.invalidate(); timer = nil
        monitors.forEach { NSEvent.removeMonitor($0) }; monitors = []
        outline?.orderOut(nil); tag?.orderOut(nil); outline = nil; tag = nil
        removeTapWhenIdle()
    }

    fileprivate func finish(click p: CGPoint?) {
        guard active, let t = target else { return }
        var t2 = t; t2.frame = frame
        appLog("pick-start: " + (p.map { "click at \(Int($0.x)),\(Int($0.y)) (swallowed) selection=\(selectionDescription())" } ?? "Return → top of visible text"))
        MagicCleaner.shared.armForRead(windowID: t.windowID)
        end(reason: nil)
        Reader.shared.startPicked(t2, at: p)
    }

    /// True when the click should be swallowed.
    fileprivate func clickEvent(_ p: CGPoint) -> Bool {
        guard active, let t = target else { return false }
        if frame.contains(p), MagicCleaner.shared.hits(panelPoint(p)) {   // the sparkles button: an explicit, optional AI cleanup request
            swallowUp = true
            DispatchQueue.main.async { MagicCleaner.shared.start(t) }
            return true
        }
        if frame.contains(p), !Reader.pointInOwnWindow(p), Reader.topWindowID(at: p) == t.windowID {
            swallowUp = true
            DispatchQueue.main.async { self.finish(click: p) }
            return true
        }
        DispatchQueue.main.async { self.end(reason: "click outside the window at \(Int(p.x)),\(Int(p.y))") }
        return false
    }

    fileprivate func key(_ code: Int64) {
        if code == 53 { if !MagicCleaner.shared.cancelRequest() { end(reason: "Esc") } } else { finish(click: nil) }
    }

    // MARK: Following the window

    private func poll() {
        guard active, let t = target else { return }
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        guard let w = list.compactMap(Reader.windowInfo).first(where: { $0.id == t.windowID }) else {
            missing += 1
            if missing >= 3 { end(reason: "window closed or not on this Space") }
            return
        }
        missing = 0
        if w.frame != frame { frame = w.frame; place() }
        updateTag()
    }

    private func appKitRect(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - r.maxY, width: r.width, height: r.height) }

    private func place() { outline?.setFrame(appKitRect(frame.insetBy(dx: -Self.pad, dy: -Self.pad)), display: true) }

    private func panelPoint(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - (frame.minX - Self.pad), y: p.y - (frame.minY - Self.pad)) }

    private func updateTag() {
        guard active, let tag else { return }
        let m = NSEvent.mouseLocation, primaryH = NSScreen.screens.first?.frame.height ?? 0
        let gp = CGPoint(x: m.x, y: primaryH - m.y)
        MagicCleaner.shared.updateHover(panelPoint(gp))
        guard frame.contains(gp), !MagicCleaner.shared.hover else { if tag.isVisible { tag.orderOut(nil) }; return }
        var o = NSPoint(x: m.x + 14, y: m.y - 14 - tag.frame.height)
        if let s = NSScreen.screens.first(where: { $0.frame.contains(m) }) {
            let v = s.visibleFrame
            if o.x + tag.frame.width > v.maxX { o.x = m.x - 14 - tag.frame.width }
            if o.y < v.minY { o.y = m.y + 14 }
            o.x = max(v.minX, o.x); o.y = min(max(v.minY, o.y), v.maxY - tag.frame.height)
        }
        tag.setFrameOrigin(o)
        if !tag.isVisible { tag.orderFrontRegardless() }
    }

    private func makePanel(size: CGSize, hosting: NSView) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = false; p.isReleasedWhenClosed = false
        p.contentView = hosting
        return p
    }

    private func selectionDescription() -> String {
        guard let pid = target?.pid, AXTextSource.isTrusted(prompt: false) else { return "?" }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var f: CFTypeRef?, r: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f,
              AXUIElementCopyAttributeValue(f as! AXUIElement, kAXSelectedTextRangeAttribute as CFString, &r) == .success, let r,
              CFGetTypeID(r) == AXValueGetTypeID() else { return "none" }
        var cf = CFRange()
        return AXValueGetValue(r as! AXValue, .cfRange, &cf) ? "\(cf.location)+\(cf.length)" : "none"
    }

    // MARK: Event tap (mouse down/up/drag, and Return/Esc key events)

    private func installTap() {
        tapGen += 1
        if tap != nil { return }
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                        callback: pickTapCallback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            appLog("pick-start: event tap unavailable (clicks will not be swallowed)"); return
        }
        tap = t
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func removeTapWhenIdle() {
        let g = tapGen
        func remove() {
            guard g == tapGen, !active, let t = tap else { return }
            CGEvent.tapEnable(tap: t, enable: false)
            if let s = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
            CFMachPortInvalidate(t); tap = nil; tapSource = nil; swallowUp = false; swallowedKeys = []
        }
        if swallowUp || !swallowedKeys.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { remove() } } else { remove() }
    }

    fileprivate func idleAfterRelease() { if !active && !swallowUp && swallowedKeys.isEmpty { removeTapWhenIdle() } }
    fileprivate func reenable() { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } }
}

private func pickTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    let me = Unmanaged<PickStart>.fromOpaque(info).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput: me.reenable()
    case .leftMouseDown:
        if me.clickEvent(event.location) { return nil }
    case .leftMouseDragged:
        if me.swallowUp { return nil }
    case .leftMouseUp:
        if me.swallowUp { me.swallowUp = false; DispatchQueue.main.async { me.idleAfterRelease() }; return nil }
    case .keyDown:
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        guard code == 36 || code == 76 || code == 53, event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty else { break }
        if me.active {
            me.swallowedKeys.insert(code)
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { DispatchQueue.main.async { me.key(code) } }
            return nil
        } else if me.swallowedKeys.contains(code) { return nil }   // key still held (auto-repeat) after the mode ended
    case .keyUp:
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if me.swallowedKeys.remove(code) != nil { DispatchQueue.main.async { me.idleAfterRelease() }; return nil }
    default: break
    }
    return Unmanaged.passUnretained(event)
}

// MARK: Views

/// Pulsing accent outline around the window plus the hint chip near its bottom edge.
private struct PickOutlineView: View {
    let reduceMotion: Bool
    var magicAvailable = false
    @ObservedObject var magic: MagicCleaner
    @State private var bright = false
    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(reduceMotion || bright ? 0.95 : 0.45), lineWidth: 2.5)
                .shadow(color: Color.accentColor.opacity(reduceMotion ? 0.35 : (bright ? 0.55 : 0.15)), radius: 5)
                .padding(PickStart.pad)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: bright)
            HStack(spacing: 7) {
                Text("Click a sentence to start")
                dot
                key("↩"); Text("top")
                dot
                key("esc")
                if magicAvailable { dot; MagicChipControl(magic: magic) }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
            .padding(.bottom, PickStart.pad + 18)
            .transaction { $0.animation = nil }
            if magicAvailable {
                VStack(spacing: 8) {
                    if magic.state == .loading { MagicLoadingCard(reduceMotion: reduceMotion).transition(.opacity) }
                    else if let n = magic.notice { MagicNoticeView(text: n).transition(.opacity) }
                    else if magic.hover, magic.state == .idle { MagicTooltip().transition(.opacity.animation(.easeIn(duration: 0.15).delay(0.5))) }
                }
                .animation(.easeInOut(duration: 0.2), value: magic.state)
                .padding(.bottom, PickStart.pad + 18 + 40)
            }
        }
        .coordinateSpace(name: "pickPanel")
        .onAppear { if !reduceMotion { bright = true } }
    }
    private var dot: some View { Text("·").foregroundStyle(.secondary) }
    private func key(_ s: String) -> some View {
        Text(s).font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
    }
}

/// "Click to start here" with a tiny animated 3-bar waveform; follows the pointer.
private struct PickTagView: View {
    let reduceMotion: Bool
    @State private var up = false
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(Color.accentColor)
            Text("Click to start here").font(.system(size: 12, weight: .medium))
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    Capsule().fill(Color.accentColor).frame(width: 2.5, height: reduceMotion ? [6, 10, 7][i] : (up ? [11, 5, 10][i] : [5, 11, 6][i]))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45 + Double(i) * 0.12).repeatForever(autoreverses: true), value: up)
                }
            }.frame(height: 12)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 4, y: 1)
        .fixedSize()
        .frame(width: 190, height: 34, alignment: .leading)
        .onAppear { up = true }
    }
}
