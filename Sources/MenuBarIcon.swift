import SwiftUI
import AppKit
import Combine

/// The menu bar glyph: a waveform that gently pulses while reading (template image, so it follows the menu bar's light/dark),
/// static when idle or paused. With Reduce Motion it never animates; reading shows a different static glyph instead.
/// "Click to jump" mode adds a small dot.
final class MenuBarIcon: ObservableObject {
    static let shared = MenuBarIcon()
    @Published private(set) var image: NSImage = MenuBarIcon.make(symbol: "waveform", value: nil, dot: false)

    static let pulse: [CGFloat] = [0.25, 0.5, 0.75, 1.0, 0.75, 0.5]       // variable-color values; ~7 fps
    private var frames: [Bool: [NSImage]] = [:]                                    // by dot
    private var timer: Timer?
    private var index = 0
    private var reading = false, dot = false
    private var bag = Set<AnyCancellable>()
    private let debug = CommandLine.arguments.contains("--debug-icon")
    private let forceReduce = CommandLine.arguments.contains("--debug-reduce-motion")

    private var reduceMotion: Bool { forceReduce || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func attach(speaker: Speaker) {
        speaker.$isSpeaking.combineLatest(speaker.$isPaused).map { $0 && !$1 }.removeDuplicates()
            .sink { [weak self] r in DispatchQueue.main.async { self?.reading = r; self?.refresh() } }.store(in: &bag)
        ClickJump.shared.$mode.removeDuplicates()
            .sink { [weak self] d in DispatchQueue.main.async { self?.dot = d; self?.refresh() } }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    private func refresh() {
        timer?.invalidate(); timer = nil
        let motion = reading && !reduceMotion
        if motion {
            index = 0
            image = frame(0)
            let t = Timer(timeInterval: 0.14, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.index = (self.index + 1) % Self.pulse.count
                self.image = self.frame(self.index)
                if self.debug { appLog("icon: frame \(self.index) value=\(Self.pulse[self.index]) dot=\(self.dot)") }
            }
            RunLoop.main.add(t, forMode: .common); timer = t
        } else {
            image = Self.make(symbol: reading ? "waveform.circle" : "waveform", value: nil, dot: dot)
        }
        if debug { appLog("icon: state reading=\(reading) animating=\(motion) reduceMotion=\(reduceMotion) dot=\(dot)") }
    }

    private func frame(_ i: Int) -> NSImage {
        if frames[dot] == nil { frames[dot] = Self.pulse.map { Self.make(symbol: "waveform", value: $0, dot: dot) } }
        return frames[dot]![i]
    }

    /// Template image of an SF Symbol (optionally a variable-value frame), with an optional dot at the top right.
    static func make(symbol: String, value: CGFloat?, dot: Bool) -> NSImage {
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        let base = (value.flatMap { NSImage(systemSymbolName: symbol, variableValue: Double($0), accessibilityDescription: "Read Aloud") }
                    ?? NSImage(systemSymbolName: symbol, accessibilityDescription: "Read Aloud"))?.withSymbolConfiguration(cfg)
            ?? NSImage(size: NSSize(width: 18, height: 18))
        let size = NSSize(width: ceil(base.size.width), height: ceil(base.size.height))
        let img = NSImage(size: size, flipped: false) { rect in
            base.draw(in: NSRect(x: (size.width - base.size.width) / 2, y: (size.height - base.size.height) / 2, width: base.size.width, height: base.size.height))
            if dot {
                let d = NSRect(x: rect.maxX - 5, y: rect.maxY - 5, width: 5, height: 5)
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: d.insetBy(dx: -1.5, dy: -1.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill(); NSBezierPath(ovalIn: d).fill()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

/// Debug (--render-icon <prefix>): writes every glyph state, enlarged on white, to PNGs.
func renderMenuBarIcons(prefix: String) {
    let states: [(String, NSImage)] =
        MenuBarIcon.pulse.enumerated().map { ("pulse\($0.offset)", MenuBarIcon.make(symbol: "waveform", value: $0.element, dot: false)) }
        + [("idle", MenuBarIcon.make(symbol: "waveform", value: nil, dot: false)), ("reduce", MenuBarIcon.make(symbol: "waveform.circle", value: nil, dot: false)),
           ("dot", MenuBarIcon.make(symbol: "waveform", value: 0.75, dot: true))]
    let s: CGFloat = 6, pad: CGFloat = 6
    let w = states.reduce(0) { $0 + $1.1.size.width * s + pad }, h = (states.map { $0.1.size.height }.max() ?? 18) * s + pad * 2
    let out = NSImage(size: NSSize(width: w + pad, height: h))
    out.lockFocus()
    NSColor.white.setFill(); NSRect(origin: .zero, size: out.size).fill()
    var x = pad
    for (_, img) in states {
        let tinted = NSImage(size: img.size, flipped: false) { r in img.draw(in: r); NSColor.black.setFill(); r.fill(using: .sourceAtop); return true }
        tinted.draw(in: NSRect(x: x, y: pad, width: img.size.width * s, height: img.size.height * s)); x += img.size.width * s + pad
    }
    out.unlockFocus()
    if let tiff = out.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: prefix + "-icons.png"))
    }
}

/// A non-activating floating panel: it can become key (for its controls) without activating the app, so the menu bar stays as is.
final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Owns the menu bar status item and its floating panel directly (instead of SwiftUI's MenuBarExtra), so the open/closed state
/// is always known and a click on the icon always toggles it. The panel never activates the app (like a menu bar "floating chat").
final class StatusController: NSObject {
    static let shared = StatusController()
    var speaker: Speaker?
    private var item: NSStatusItem?
    private var panel: MenuPanel?
    private var host: NSHostingController<PopoverView>?
    private var sizeObs: NSKeyValueObservation?
    private var isShown: Bool { panel?.isVisible ?? false }
    private var bag = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?
    private var localEventMonitor: Any?

    func install() {
        guard item == nil, let speaker else { return }
        let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        it.autosaveName = "ReadAloud"
        it.button?.image = MenuBarIcon.shared.image
        it.button?.target = self
        it.button?.action = #selector(toggle)
        it.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        it.button?.toolTip = "Read Aloud"
        item = it
        appLog("status item: installed after application launch (pid=\(getpid()))")
        MenuBarIcon.shared.$image.receive(on: DispatchQueue.main).sink { [weak it] in it?.button?.image = $0 }.store(in: &bag)
        let h = NSHostingController(rootView: PopoverView(speaker: speaker))
        h.sizingOptions = .preferredContentSize
        host = h
        if CommandLine.arguments.contains("--debug-status-events") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if let b = it.button, let w = b.window {
                    appLog("status diagnostic: button=\(b.frame) enabled=\(b.isEnabled) hidden=\(b.isHidden) window=\(w.windowNumber) frame=\(w.frame) visible=\(w.isVisible) ignoresMouse=\(w.ignoresMouseEvents) level=\(w.level.rawValue)")
                }
            }
        }
        // Debug: --debug-status-click "t1,t2,..." calls the status button's performClick at those seconds (no real mouse).
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--debug-mouse-status"), i + 1 < a.count {
            for t in a[i + 1].split(separator: ",").compactMap({ Double($0) }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                    let before = self?.isShown ?? false
                    self?.syntheticClick()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { appLog("debug-mouse-status: shown \(before) -> \(self?.isShown ?? false)") }
                }
            }
        }
        if let i = a.firstIndex(of: "--debug-status-click"), i + 1 < a.count {
            for t in a[i + 1].split(separator: ",").compactMap({ Double($0) }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                    self?.item?.button?.performClick(nil)
                    appLog("debug-status-click: shown=\(self?.isShown ?? false)")
                }
            }
        }
    }

    /// Debug: posts a real (synthetic) mouse click at the centre of the status item, retrying if the pointer was moved by the user.
    func syntheticClick() {
        guard let w = item?.button?.window, let h = NSScreen.screens.first?.frame.height else { return }
        let p = CGPoint(x: w.frame.midX, y: h - w.frame.midY)
        CGWarpMouseCursorPosition(p)
        for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(40_000)
        }
    }

    @objc private func toggle() {
        appLog("status item: clicked (shown=\(isShown))")
        if isShown { close() } else { open() }
    }

    private func makePanel(_ h: NSHostingController<PopoverView>) -> MenuPanel {
        let p = MenuPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let fx = NSVisualEffectView()
        fx.material = .popover
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true
        fx.layer?.borderWidth = 0.5
        fx.layer?.borderColor = NSColor.separatorColor.cgColor
        h.view.translatesAutoresizingMaskIntoConstraints = false
        fx.addSubview(h.view)
        NSLayoutConstraint.activate([
            h.view.leadingAnchor.constraint(equalTo: fx.leadingAnchor), h.view.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            h.view.topAnchor.constraint(equalTo: fx.topAnchor), h.view.bottomAnchor.constraint(equalTo: fx.bottomAnchor)])
        p.contentView = fx
        sizeObs = h.observe(\.preferredContentSize) { [weak self] _, _ in DispatchQueue.main.async { self?.reposition() } }
        return p
    }

    /// Sizes the panel to its content and places it just below the icon, kept fully on the icon's screen.
    private func reposition() {
        guard let p = panel, let h = host, let bw = item?.button?.window else { return }
        let size = h.view.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let icon = bw.frame
        let screen = bw.screen ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 6, margin: CGFloat = 8
        var x = icon.midX - size.width / 2
        x = min(max(x, vis.minX + margin), vis.maxX - size.width - margin)
        let y = max(vis.minY + margin, min(icon.minY - gap - size.height, vis.maxY - size.height))
        p.setFrame(NSRect(x: x, y: y, width: size.width, height: min(size.height, vis.height - margin)), display: true)
    }

    func open() {
        guard item?.button != nil, let h = host else { return }
        if panel == nil { panel = makePanel(h) }
        h.view.layoutSubtreeIfNeeded()
        reposition()
        panel?.orderFrontRegardless()
        monitorDismissal()
        appLog("status item: panel opened (appActive=\(NSApp.isActive) frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil") frame=\(panel?.frame ?? .zero))")
    }

    func close() {
        stopMonitoringDismissal()
        panel?.orderOut(nil)
    }

    private func monitorDismissal() {
        stopMonitoringDismissal()
        // The panel does not activate the app, so Esc usually arrives as a key event for another app (needs Accessibility permission).
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] e in
            if e.type == .keyDown && e.keyCode != 53 { return }
            self?.close()
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.close(); return nil }
            } else if event.window !== self.item?.button?.window,
                      event.window !== self.panel,
                      (event.window?.level.rawValue ?? 0) < NSWindow.Level.popUpMenu.rawValue {
                self.close()
            }
            return event
        }
    }

    private func stopMonitoringDismissal() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        outsideClickMonitor = nil
        localEventMonitor = nil
    }
}
