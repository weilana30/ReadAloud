import AppKit
import SwiftUI
import CoreGraphics
import ScreenCaptureKit

/// A window the user chose to read. Shared contract between the picker and Reader.
struct PickedWindow: Codable, Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleID: String?
    let title: String?
    let frame: CGRect
}

private let excludedOwners: Set<String> = ["Window Server", "Dock", "Control Center", "Notification Center", "SystemUIServer", "Menubar", "Spotlight"]

private func pickerAnimation() -> Animation? {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)
}

// MARK: Window enumeration

/// Eligible layer-0 windows from CoreGraphics, front-to-back (z-order approximates MRU).
private func cgWindows() -> [PickedWindow] {
    guard let arr = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    let me = ProcessInfo.processInfo.processIdentifier
    var out: [PickedWindow] = []
    for d in arr {
        guard (d[kCGWindowLayer as String] as? Int) == 0,
              let pid = d[kCGWindowOwnerPID as String] as? Int32, pid != me,
              let id = d[kCGWindowNumber as String] as? UInt32,
              let bd = d[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
              let owner = d[kCGWindowOwnerName as String] as? String, !excludedOwners.contains(owner),
              (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.01, r.width > 1, r.height > 1 else { continue }
        let t = d[kCGWindowName as String] as? String
        out.append(PickedWindow(windowID: id, pid: pid, appName: owner, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                                title: (t?.isEmpty ?? true) ? nil : t, frame: r))
    }
    return out
}

private struct PickerItem: Identifiable {
    let picked: PickedWindow
    let sc: SCWindow?
    let icon: NSImage?
    var id: CGWindowID { picked.windowID }
    var label: String { picked.title ?? picked.appName }
}

private func loadItems() async -> [PickerItem] {
    let order = Dictionary(cgWindows().enumerated().map { ($1.windowID, $0) }, uniquingKeysWith: { a, _ in a })
    guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return [] }
    let me = ProcessInfo.processInfo.processIdentifier
    let items: [PickerItem] = content.windows.compactMap { w in
        guard w.isOnScreen, w.windowLayer == 0, w.frame.width >= 200, w.frame.height >= 150,
              let app = w.owningApplication, app.processID != me, !excludedOwners.contains(app.applicationName),
              !app.applicationName.isEmpty, order[w.windowID] != nil else { return nil }
        let p = PickedWindow(windowID: w.windowID, pid: app.processID, appName: app.applicationName, bundleID: app.bundleIdentifier,
                             title: (w.title?.isEmpty ?? true) ? nil : w.title, frame: w.frame)
        return PickerItem(picked: p, sc: w, icon: NSRunningApplication(processIdentifier: app.processID)?.icon)
    }
    return items.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
}

private func captureThumb(_ w: SCWindow, width: Int = 480) async -> CGImage? {
    let filter = SCContentFilter(desktopIndependentWindow: w)
    let cfg = SCStreamConfiguration()
    cfg.width = width
    cfg.height = max(1, Int(CGFloat(width) * w.frame.height / max(1, w.frame.width)))
    cfg.showsCursor = false
    return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
}

// MARK: Grid view

private final class PickerModel: ObservableObject {
    @Published var items: [PickerItem] = []
    @Published var thumbs: [CGWindowID: CGImage] = [:]
    var onPick: (PickerItem) -> Void = { _ in }
    var onCancel: () -> Void = {}
    var onClickMode: () -> Void = {}
}

private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView(); v.material = .hudWindow; v.blendingMode = .behindWindow; v.state = .active; return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

private let gridColumns = 3, gridWidth: CGFloat = 780, cellHeight: CGFloat = 196, headerHeight: CGFloat = 58

private struct PickerCell: View {
    let item: PickerItem
    let thumb: CGImage?
    let onTap: () -> Void
    @State private var hover = false
    @State private var pressed = false
    private var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08))
                if let thumb {
                    Image(decorative: thumb, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(4)
                } else if let icon = item.icon {
                    Image(nsImage: icon).resizable().frame(width: 40, height: 40).opacity(0.4)
                }
            }
            .frame(height: 136)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(hover ? 0.25 : 0.1), lineWidth: 0.5))
            .shadow(color: .black.opacity(hover ? 0.3 : 0), radius: hover ? 10 : 0, y: hover ? 4 : 0)
            .scaleEffect(reduce ? 1 : pressed ? 0.97 : hover ? 1.03 : 1)
            HStack(spacing: 5) {
                if let icon = item.icon { Image(nsImage: icon).resizable().frame(width: 16, height: 16) }
                Text(item.label).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(hover ? Color.primary : Color.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(pickerAnimation()) { hover = h } }
        .onTapGesture {
            withAnimation(pickerAnimation()) { pressed = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(pickerAnimation()) { pressed = false }
                onTap()
            }
        }
    }
}

/// Plain-view button (system buttons do not render offscreen).
private struct HeaderButton: View {
    let title: String
    let symbol: String?
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol) }
            Text(title)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 11).frame(height: 26)
        .background(Capsule().fill(Color.primary.opacity(hover ? 0.16 : 0.08)))
        .contentShape(Capsule())
        .onHover { hover = $0 }
        .onTapGesture(perform: action)
    }
}

private struct PickerView: View {
    @ObservedObject var model: PickerModel
    var solidBackdrop = false      // offscreen rendering cannot draw NSVisualEffectView
    var maxItems = Int.max

    var body: some View {
        let shown = Array(model.items.prefix(maxItems))
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Choose a window to read").font(.system(size: 15, weight: .semibold))
                Spacer()
                HeaderButton(title: "Click a window", symbol: "cursorarrow.click") { model.onClickMode() }
                HeaderButton(title: "Cancel", symbol: nil) { model.onCancel() }
            }
            .padding(.horizontal, 20).frame(height: headerHeight)
            Divider().opacity(0.5)
            if shown.isEmpty {
                Text("No windows found").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let rows = stride(from: 0, to: shown.count, by: gridColumns).map { Array(shown[$0..<min($0 + gridColumns, shown.count)]) }
                let grid = VStack(spacing: 12) {
                    ForEach(rows.indices, id: \.self) { r in
                        HStack(alignment: .top, spacing: 16) {
                            ForEach(rows[r]) { it in
                                PickerCell(item: it, thumb: model.thumbs[it.id]) { model.onPick(it) }
                            }
                            ForEach(0..<(gridColumns - rows[r].count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity) }
                        }
                    }
                }.padding(20)
                if maxItems == .max { ScrollView { grid } } else { grid.frame(maxHeight: .infinity, alignment: .top) }
            }
        }
        .frame(width: gridWidth)
        .background { if solidBackdrop { Color(nsColor: .windowBackgroundColor) } else { VisualEffect() } }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
    }
}

private func panelHeight(items: Int) -> CGFloat {
    let rows = max(1, (items + gridColumns - 1) / gridColumns)
    return min(660, max(260, headerHeight + 40 + CGFloat(rows) * cellHeight))
}

private final class PickerPanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel() }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { onCancel() } else { super.keyDown(with: e) } }
}

// MARK: Click-to-pick overlay

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class OverlayView: NSView {
    unowned let owner: WindowPicker
    init(frame: NSRect, owner: WindowPicker) { self.owner = owner; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { NSCursor.crosshair.set(); owner.updateHover() }
    override func mouseEntered(with e: NSEvent) { owner.updateHover() }
    override func mouseDown(with e: NSEvent) { owner.clickPick() }
    override func rightMouseDown(with e: NSEvent) { owner.finish(nil) }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { owner.finish(nil) } }

    override func draw(_ dirty: NSRect) {
        NSColor(white: 0, alpha: 0.01).setFill()     // near-invisible, but lets the panel receive mouse events
        bounds.fill()
        guard let h = owner.hovered, let screen = window?.screen else { return }
        let primaryH = NSScreen.screens[0].frame.height
        var r = CGRect(x: h.frame.minX, y: primaryH - h.frame.maxY, width: h.frame.width, height: h.frame.height)
        r.origin.x -= screen.frame.minX; r.origin.y -= screen.frame.minY
        guard r.intersects(bounds) else { return }
        let path = NSBezierPath(roundedRect: r.insetBy(dx: 1.5, dy: 1.5), xRadius: 10, yRadius: 10)
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill(); path.fill()
        NSColor.controlAccentColor.setStroke(); path.lineWidth = 3; path.stroke()
        let text = "\(h.appName)" + (h.title.map { " — \($0)" } ?? "")
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white]
        var size = (text as NSString).size(withAttributes: attrs)
        size.width = min(size.width, max(80, r.width - 40))
        let pill = NSRect(x: r.minX + 12, y: max(r.minY + 4, r.maxY - 12 - size.height - 8), width: size.width + 16, height: size.height + 8)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        (text as NSString).draw(with: pill.insetBy(dx: 8, dy: 4), options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin], attributes: attrs)
    }
}

// MARK: Picker controller

final class WindowPicker {
    static let shared = WindowPicker()

    private var completion: ((PickedWindow?) -> Void)?
    private var gridPanel: PickerPanel?
    private var overlays: [OverlayPanel] = []
    private var resignObserver: NSObjectProtocol?
    private var thumbTasks: [Task<Void, Never>] = []
    fileprivate var hovered: PickedWindow?

    /// Shows the picker; calls completion on the main thread with the chosen window, or nil if cancelled.
    func present(completion: @escaping (PickedWindow?) -> Void) {
        DispatchQueue.main.async {
            if self.completion != nil { self.finish(nil) }
            self.completion = completion
            Task {
                let items = await loadItems()
                await MainActor.run { if self.completion != nil { self.showGrid(items) } }
            }
        }
    }

    // MARK: Grid

    private func showGrid(_ items: [PickerItem]) {
        let model = PickerModel()
        model.items = items
        model.onPick = { [weak self] it in self?.fadeOutThenFinish(it.picked) }
        model.onCancel = { [weak self] in self?.finish(nil) }
        model.onClickMode = { [weak self] in self?.startClickMode() }
        let size = NSSize(width: gridWidth, height: panelHeight(items: items.count))
        let panel = PickerPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .fullSizeContentView],
                                backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true; panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = true; panel.isReleasedWhenClosed = false
        panel.onCancel = { [weak self] in self?.finish(nil) }
        let host = NSHostingView(rootView: PickerView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        let screen = NSScreen.main ?? NSScreen.screens[0]
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2))
        panel.alphaValue = 0
        gridPanel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            self?.finish(nil)
        }
        thumbTasks = items.compactMap { it in
            guard let sc = it.sc else { return nil }
            return Task {
                if let img = await captureThumb(sc) { await MainActor.run { model.thumbs[it.id] = img } }
            }
        }
    }

    private func fadeOutThenFinish(_ p: PickedWindow) {
        guard let panel = gridPanel else { finish(p); return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in self?.finish(p) })
    }

    // MARK: Click mode

    private func startClickMode() {
        closeGrid()
        hovered = nil
        for screen in NSScreen.screens {
            let p = OverlayPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = false; p.ignoresMouseEvents = false
            p.acceptsMouseMovedEvents = true; p.isReleasedWhenClosed = false
            let v = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size), owner: self)
            p.contentView = v
            p.setFrame(screen.frame, display: true)
            p.makeKeyAndOrderFront(nil)
            p.makeFirstResponder(v)
            overlays.append(p)
        }
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.set()
        updateHover()
    }

    private func windowUnderCursor() -> PickedWindow? {
        let loc = NSEvent.mouseLocation
        let pt = CGPoint(x: loc.x, y: NSScreen.screens[0].frame.height - loc.y)   // CG: top-left origin of primary screen
        return cgWindows().first { $0.frame.contains(pt) }
    }

    fileprivate func updateHover() {
        let h = windowUnderCursor()
        if h != hovered { hovered = h; overlays.forEach { $0.contentView?.needsDisplay = true } }
    }

    fileprivate func clickPick() {
        updateHover()
        finish(hovered)
    }

    // MARK: Finish

    private func closeGrid() {
        if let o = resignObserver { NotificationCenter.default.removeObserver(o); resignObserver = nil }
        thumbTasks.forEach { $0.cancel() }; thumbTasks = []
        gridPanel?.close(); gridPanel = nil
    }

    fileprivate func finish(_ picked: PickedWindow?) {
        guard let done = completion else { return }
        completion = nil
        closeGrid()
        overlays.forEach { $0.close() }; overlays = []
        hovered = nil
        if let p = picked, let b = p.bundleID, let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: "lastPicked.\(b)")
        }
        done(picked)
    }

    // MARK: Last pick

    /// The last window picked for this app, if it is still on screen (windowID/frame refreshed).
    func lastPicked(bundleID: String) -> PickedWindow? {
        guard let data = UserDefaults.standard.data(forKey: "lastPicked.\(bundleID)"),
              let saved = try? JSONDecoder().decode(PickedWindow.self, from: data) else { return nil }
        let wins = cgWindows().filter { $0.bundleID == bundleID }
        let m = wins.first { $0.windowID == saved.windowID }
            ?? wins.first { saved.title != nil && $0.title == saved.title }
            ?? wins.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        return m
    }

    // MARK: Debug hooks

    /// Handles `--list-windows` and `--render-picker <path.png>`; never returns when a flag is present.
    static func runDebugIfRequested() -> Bool {
        let args = CommandLine.arguments
        let list = args.contains("--list-windows")
        guard list || args.contains("--render-picker") else { return false }
        _ = NSApplication.shared
        var outPath = ""
        if let i = args.firstIndex(of: "--render-picker"), i + 1 < args.count { outPath = args[i + 1] }
        let out = outPath
        Task {
            let items = await loadItems()
            if list {
                for it in items {
                    let p = it.picked
                    print("\(p.windowID)\t\(p.appName)\t\(p.title ?? "-")\t\(NSStringFromRect(p.frame))")
                }
                exit(0)
            }
            var got: [CGWindowID: CGImage] = [:]
            await withTaskGroup(of: (CGWindowID, CGImage?).self) { g in
                for it in items.prefix(6) { if let sc = it.sc { g.addTask { (it.id, await captureThumb(sc)) } } }
                for await (id, img) in g { got[id] = img }
            }
            let thumbs = got
            await MainActor.run {
                let model = PickerModel(); model.items = items; model.thumbs = thumbs
                let n = min(items.count, 6)
                let h = panelHeight(items: n)
                let r = ImageRenderer(content: PickerView(model: model, solidBackdrop: true, maxItems: 6).frame(width: gridWidth, height: h))
                r.scale = 2
                guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]),
                      (try? png.write(to: URL(fileURLWithPath: out))) != nil else {
                    FileHandle.standardError.write(Data("render failed\n".utf8)); exit(1)
                }
                print("wrote \(out)")
                exit(0)
            }
        }
        RunLoop.main.run()
        return true
    }
}
