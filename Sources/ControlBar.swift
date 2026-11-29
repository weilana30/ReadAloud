import SwiftUI
import AppKit
import Combine

private func barLog(_ m: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ReadAloud.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(m)\n"
    guard let d = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: url) }
}

// MARK: Panel

/// Borderless, non-activating panel. A click on the collapsed orb (mouse up without a drag) calls `onOrbClick`.
final class OrbPanel: NSPanel {
    var onOrbClick: (() -> Void)?
    private var downOrigin: NSPoint?

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false                 // the orb draws its own soft shadow
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Explicit drag handling (isMovableByWindowBackground is unreliable for non-activating panels with SwiftUI content).
    /// Press and move >= 3 pt drags the panel and swallows the gesture (no click, no button action); a press without movement is a click.
    private var downMouse: NSPoint?
    private var dragging = false

    override func sendEvent(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            downOrigin = frame.origin; downMouse = convertPoint(toScreen: e.locationInWindow); dragging = false
            super.sendEvent(e)
        case .leftMouseDragged:
            guard let dm = downMouse, let o = downOrigin else { super.sendEvent(e); return }
            let m = convertPoint(toScreen: e.locationInWindow)
            if !dragging, hypot(m.x - dm.x, m.y - dm.y) >= 3 {
                dragging = true
                // cancel any button tracking: release far outside the window
                if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -5000, y: -5000), modifierFlags: [], timestamp: e.timestamp,
                                               windowNumber: windowNumber, context: nil, eventNumber: e.eventNumber, clickCount: 1, pressure: 0) {
                    super.sendEvent(up)
                }
            }
            if dragging { setFrameOrigin(NSPoint(x: o.x + m.x - dm.x, y: o.y + m.y - dm.y)) } else { super.sendEvent(e) }
        case .leftMouseUp:
            let wasDragging = dragging, had = downOrigin != nil
            downOrigin = nil; downMouse = nil; dragging = false
            if wasDragging { return }
            super.sendEvent(e)
            if had, !ignoresMouseEvents { onOrbClick?() }
        default:
            super.sendEvent(e)
        }
    }
}

// MARK: Controller

final class ControlBarController: ObservableObject {
    static let shared = ControlBarController()
    static let centerKey = "orbCenter.v2"   // v2: the default moved to screen center, so older saved spots are dropped
    static let enabledKey = "showOrb"          // new key: the old "showFloatingBar" (default off) is not carried over
    private let orbSize = OrbView.size
    private let inset: CGFloat = 8, snap: CGFloat = 24

    /// "Show orb" (gear menu). On by default. Persisted.
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            objectWillChange.send()
            if !newValue { hide() } else { syncVisibility() }
        }
    }

    @Published private(set) var isVisible = false
    let model = OrbModel()
    private var panel: OrbPanel?
    private var speaker: Speaker?
    private var bag = Set<AnyCancellable>()
    private var monitors: [Any] = []
    private var collapseWork: DispatchWorkItem?
    private var moveWork: DispatchWorkItem?
    private var forced = false
    private var loaded: Bool { speaker.map { $0.isSpeaking || $0.isPaused } ?? false }

    func attach(speaker: Speaker) {
        self.speaker = speaker
        speaker.$isSpeaking.combineLatest(speaker.$isPaused)
            .map { $0 || $1 }.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncVisibility() }.store(in: &bag)
        installMonitors()
    }

    private func syncVisibility() {
        if loaded { show() } else if !forced { hide() }
    }

    func toggle() { isVisible ? hide() : show(force: true) }

    /// Shown automatically while something is loaded and "Show orb" is on; `force` is for the debug flags.
    func show(force: Bool = false) {
        if force { forced = true }
        guard force || (enabled && loaded), !isVisible, !SelfTest.shared.active, let speaker else { return }   // --selftest-pages runs without UI
        if panel == nil { buildPanel(speaker) }
        guard let panel else { return }
        isVisible = true
        model.expanded = false
        panel.setFrame(panelFrame(orb: initialOrbFrame()), display: true)
        panel.orderFrontRegardless()
        panel.ignoresMouseEvents = false
        let args = CommandLine.arguments
        if args.contains("--show-bar") || args.contains("--debug-speak") || args.contains("--debug-orb") || args.contains("--debug-drag") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak panel] in
                guard let self, let panel else { return }
                barLog("orb: windowNumber=\(panel.windowNumber) key=\(panel.isKeyWindow) appActive=\(NSApp.isActive) visible=\(panel.isVisible) frame=\(NSStringFromRect(panel.frame)) orb=\(NSStringFromRect(self.orbFrame())) screenVisibleCenter=\(NSStringFromPoint(NSPoint(x: self.screenInUse().visibleFrame.midX, y: self.screenInUse().visibleFrame.midY)))")
            }
            if args.contains("--debug-drag") {   // synthetic press-drag-release on the orb, then log frames
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak panel] in
                    guard let self, let panel else { return }
                    let o = self.orbFrame(), start = NSPoint(x: o.midX, y: o.midY)
                    func ev(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
                        NSEvent.mouseEvent(with: t, location: panel.convertPoint(fromScreen: p), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    barLog("drag: before frame=\(NSStringFromRect(panel.frame))")
                    if let e = ev(.leftMouseDown, start) { panel.sendEvent(e) }
                    for i in 1...10 { if let e = ev(.leftMouseDragged, NSPoint(x: start.x - 30 * Double(i), y: start.y + 20 * Double(i))) { panel.sendEvent(e) } }
                    if let e = ev(.leftMouseUp, NSPoint(x: start.x - 300, y: start.y + 200)) { panel.sendEvent(e) }
                    barLog("drag: after frame=\(NSStringFromRect(panel.frame)) playing=\(self.speaker?.isSpeaking ?? false) paused=\(self.speaker?.isPaused ?? false)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { barLog("drag: settled frame=\(NSStringFromRect(panel.frame)) saved=\(UserDefaults.standard.string(forKey: Self.centerKey) ?? "nil") screenVisible=\(NSStringFromRect(self.screenInUse().visibleFrame))") }
                }
            }
            if args.contains("--debug-orb") {   // simulate hover: expand at 3 s, leave at 6 s (collapse 1.5 s later)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in barLog("orb: debug hover in"); self?.setHover(true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in barLog("orb: debug hover out"); self?.setHover(false) }
            }
        }
    }

    func hide() {
        collapseWork?.cancel()
        model.expanded = false
        panel?.orderOut(nil)
        isVisible = false
    }

    /// Stop: a full stop, not a pause, so the popover goes back to "Start reading".
    func close() {
        forced = false
        Reader.shared.stopAll()
        hide()
    }

    private func buildPanel(_ speaker: Speaker) {
        let p = OrbPanel(size: OrbView.panelSize)
        let host = NSHostingView(rootView: OrbView(speaker: speaker, model: model))
        host.sizingOptions = []
        p.contentView = host
        p.onOrbClick = { [weak self] in
            guard let self, !self.model.expanded else { return }
            self.speaker?.togglePlayPause()
        }
        panel = p
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self] _ in
            self?.panelMoved()
        }
    }

    // MARK: Geometry (the panel is always expanded-size; the orb sits at its leading or trailing end)

    private var margin: CGFloat { OrbView.margin }

    private func orbFrame() -> NSRect {
        guard let panel else { return .zero }
        let f = panel.frame
        let x = model.anchorTrailing ? f.maxX - margin - orbSize : f.minX + margin
        return NSRect(x: x, y: f.minY + margin, width: orbSize, height: orbSize)
    }

    private func shapeRect() -> NSRect {
        let o = orbFrame()
        guard model.expanded else { return o }
        let w = OrbView.expandedWidth
        return NSRect(x: model.anchorTrailing ? o.maxX - w : o.minX, y: o.minY, width: w, height: orbSize)
    }

    private func panelFrame(orb o: NSRect) -> NSRect {
        let vf = screen(containing: o).visibleFrame
        model.anchorTrailing = o.midX > vf.midX             // expand inward
        let size = OrbView.panelSize
        let x = model.anchorTrailing ? o.maxX + margin - size.width : o.minX - margin
        return NSRect(x: x, y: o.minY - margin, width: size.width, height: size.height)
    }

    private func screen(containing r: NSRect) -> NSScreen {
        NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// The screen in use: the one holding the window being read, else the one under the pointer, else main.
    private func screenInUse() -> NSScreen {
        if let f = Reader.shared.target?.frame, !f.isEmpty, let primary = NSScreen.screens.first {
            let r = NSRect(x: f.minX, y: primary.frame.height - f.maxY, width: f.width, height: f.height)   // CG (top-left) -> AppKit
            let best = NSScreen.screens.max { $0.frame.intersection(r).width * $0.frame.intersection(r).height
                                            < $1.frame.intersection(r).width * $1.frame.intersection(r).height }
            if let best, best.frame.intersects(r) { return best }
        }
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(m) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func initialOrbFrame() -> NSRect {
        let vf = screenInUse().visibleFrame
        if let s = UserDefaults.standard.string(forKey: Self.centerKey) {
            let c = NSPointFromString(s)
            if vf.contains(c) {    // a dragged position only counts on the screen in use
                return clampedOrb(NSRect(x: c.x - orbSize / 2, y: c.y - orbSize / 2, width: orbSize, height: orbSize))
            }
        }
        return NSRect(x: vf.midX - orbSize / 2, y: vf.midY - orbSize / 2, width: orbSize, height: orbSize)   // default: screen center
    }

    private func clampedOrb(_ r: NSRect) -> NSRect {
        let vf = screen(containing: r).visibleFrame
        var o = r
        o.origin.x = min(max(o.origin.x, vf.minX), vf.maxX - o.width)
        o.origin.y = min(max(o.origin.y, vf.minY), vf.maxY - o.height)
        return o
    }

    // MARK: Drag, snap, persist

    private func panelMoved() {
        moveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.dragEnded() }
        moveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    private func dragEnded() {
        guard let panel else { return }
        if NSEvent.pressedMouseButtons != 0 { panelMoved(); return }   // still dragging
        var o = orbFrame()
        let vf = screen(containing: o).visibleFrame
        if abs(o.minX - vf.minX) < snap { o.origin.x = vf.minX + inset }
        else if abs(vf.maxX - o.maxX) < snap { o.origin.x = vf.maxX - inset - orbSize }
        if abs(o.minY - vf.minY) < snap { o.origin.y = vf.minY + inset }
        else if abs(vf.maxY - o.maxY) < snap { o.origin.y = vf.maxY - inset - orbSize }
        o = clampedOrb(o)
        let target = panelFrame(orb: o)              // may flip the expand side without moving the orb
        if target != panel.frame { panel.setFrame(target, display: true, animate: false) }
        UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: o.midX, y: o.midY)), forKey: Self.centerKey)
    }

    // MARK: Hover (pointer tracking so transparent margins stay click-through)

    private func setHover(_ inside: Bool) {
        collapseWork?.cancel()
        if inside {
            if !model.expanded { model.expanded = true }
        } else if model.expanded {
            let w = DispatchWorkItem { [weak self] in self?.model.expanded = false }
            collapseWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
        }
    }

    private func pointerMoved() {
        guard isVisible, let panel else { return }
        let p = NSEvent.mouseLocation
        let r = shapeRect()
        let inside = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).contains(p)
        if NSEvent.pressedMouseButtons == 0 || inside { panel.ignoresMouseEvents = !inside }
        let wasInside = collapseWork == nil
        if inside { setHover(true) } else if model.expanded && (wasInside || collapseWork?.isCancelled == true) { setHover(false) }
    }

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        let types: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: types, handler: { [weak self] _ in self?.pointerMoved() }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: types, handler: { [weak self] e in self?.pointerMoved(); return e }) { monitors.append(m) }
    }
}

// MARK: Offscreen rendering (--render-bar <path>)

@MainActor
func renderControlBar(path: String, speaker: Speaker) {
    speaker.forward(); speaker.forward()
    func render(_ scheme: ColorScheme, expanded: Bool, trailing: Bool = false, to file: String) {
        let model = OrbModel()
        model.expanded = expanded
        model.anchorTrailing = trailing
        let view = OrbView(speaker: speaker, model: model, solidBackdrop: true)
            .padding(10)
            .background(scheme == .dark ? Color(white: 0.3) : Color(white: 0.8))
            .environment(\.colorScheme, scheme)
        let r = ImageRenderer(content: view)
        r.scale = 4
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: file))
        }
    }
    for playing in [true, false] {
        if playing { speaker.play() } else { speaker.pause() }
        let tag = playing ? "" : "-paused"
        render(.light, expanded: true, to: path + "-light" + tag + ".png")
        render(.dark, expanded: true, to: path + "-dark" + tag + ".png")
        render(.light, expanded: false, to: path + "-light-min" + tag + ".png")
        render(.dark, expanded: false, to: path + "-dark-min" + tag + ".png")
    }
    ClickJump.shared.mode = true
    render(.light, expanded: true, to: path + "-light-jumpon.png")
    render(.light, expanded: false, to: path + "-light-min-jumpon.png")
    render(.dark, expanded: false, to: path + "-dark-min-jumpon.png")
}
