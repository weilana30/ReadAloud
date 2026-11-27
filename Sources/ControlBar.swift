import SwiftUI
import AppKit
import Combine

private func barLog(_ m: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ReadAloud.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(m)\n"
    guard let d = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: url) }
}

func uiAnimation() -> Animation? {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.25)
}
private func barAnimation() -> Animation? { uiAnimation() }

private let speedPresets: [Double] = [0.8, 1.0, 1.25, 1.5, 1.75, 2.0]

private func speedLabel(_ v: Double) -> String {
    var s = String(format: "%.2f", v)
    if s.hasSuffix("0") { s.removeLast() }
    return s + "×"
}

// MARK: Panel

final class ControlBarPanel: NSPanel {
    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: Model

final class ControlBarModel: ObservableObject {
    @Published var expanded = false
    @Published var chipHover = false
    @Published var showVoices = false { didSet { if !showVoices { scheduleCollapse() } } }
    private var work: DispatchWorkItem?

    func hover(_ h: Bool) {
        work?.cancel()
        if h { expanded = true } else { scheduleCollapse() }
    }

    func scheduleCollapse() {
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.showVoices else { return }
            self.expanded = false
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }
}

// MARK: Views

private struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { BarButtonBody(configuration: configuration) }
    struct BarButtonBody: View {
        let configuration: ButtonStyle.Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.2 : hovering ? 0.12 : 0)))
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}

private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

private struct VoiceListView: View {
    @ObservedObject var speaker: Speaker
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(speaker.voiceGroups) { g in
                    Text(g.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 6)
                    ForEach(g.voices) { v in
                        Button { speaker.voiceID = v.id } label: {
                            HStack {
                                Text(v.name)
                                Text(v.quality).foregroundStyle(.secondary)
                                Spacer()
                                if v.id == speaker.voiceID { Image(systemName: "checkmark") }
                            }
                            .font(.callout).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(10)
        }
        .frame(width: 260, height: 300)
    }
}

struct ControlBarView: View {
    @ObservedObject var speaker: Speaker
    @ObservedObject var model: ControlBarModel
    var onClose: () -> Void = {}
    var solidBackdrop = false      // offscreen rendering cannot draw NSVisualEffectView
    @State private var longPressed = false

    private var playing: Bool { speaker.isSpeaking && !speaker.isPaused }
    private var caption: String {
        if let n = speaker.notice { return n }
        if let m = speaker.statusMessage, !speaker.isSpeaking { return m }
        return speaker.currentSentence.isEmpty ? "Nothing to read" : speaker.currentSentence
    }
    /// Sentence caption with the spoken word in accent color; long sentences show a window of text around the word.
    private var captionText: Text {
        let s = speaker.currentSentence
        guard speaker.notice == nil, speaker.statusMessage == nil || speaker.isSpeaking, !s.isEmpty else { return Text(caption) }
        return Text(Self.attributedCaption(s, word: speaker.currentWordRange))
    }

    static func attributedCaption(_ s: String, word: NSRange?, maxChars: Int = 44) -> AttributedString {
        let ns = s as NSString
        var text = s, w = word
        if ns.length > maxChars, let wr = word, wr.location + wr.length <= ns.length {
            var start = max(0, wr.location - 22)
            if start > 0 {   // begin at a word boundary
                let sp = ns.range(of: " ", range: NSRange(location: start, length: wr.location - start))
                if sp.location != NSNotFound { start = sp.location + 1 }
            }
            let end = min(ns.length, wr.location + wr.length + 14)
            let tail = end < ns.length ? "…" : ""
            text = (start > 0 ? "…" : "") + ns.substring(with: NSRange(location: start, length: end - start)) + tail
            w = NSRange(location: wr.location - start + (start > 0 ? 1 : 0), length: wr.length)
        }
        var a = AttributedString(text)
        if let w, let r = Range(w, in: text) {
            let n1 = text.distance(from: text.startIndex, to: r.lowerBound), n2 = text.distance(from: text.startIndex, to: r.upperBound)
            let lo = a.index(a.startIndex, offsetByCharacters: n1), hi = a.index(a.startIndex, offsetByCharacters: n2)
            a[lo..<hi].foregroundColor = .accentColor
            a[lo..<hi].font = .system(size: 12, weight: .semibold)
        }
        return a
    }

    private var progress: Double {
        speaker.sentenceCount > 0 ? Double(speaker.currentIndex + 1) / Double(speaker.sentenceCount) : 0
    }

    var body: some View {
        HStack(spacing: 2) {
            Button { if longPressed { longPressed = false } else { speaker.back() } } label: { Image(systemName: "backward.fill") }
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                    longPressed = true; speaker.previousParagraph()
                })
                .help("Previous sentence (hold: start of paragraph)")
            Button { speaker.togglePlayPause() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace))
            }
            Button { speaker.forward() } label: { Image(systemName: "forward.fill") }

            ZStack(alignment: .leading) {
                captionText
                    .id(speaker.currentIndex)
                    .transition(.opacity)
                    .foregroundStyle(speaker.notice == nil && speaker.statusMessage == nil ? Color.secondary : Color.primary)
            }
            .font(.system(size: 12))
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .animation(barAnimation(), value: speaker.currentIndex)

            if model.expanded {
                Button {
                    speaker.speed = speedPresets.first { $0 > speaker.speed + 0.001 } ?? speedPresets[0]
                } label: {
                    Text(speedLabel(speaker.speed)).font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .frame(width: 48, height: 24)
                        .background(Capsule().fill(Color.primary.opacity(model.chipHover ? 0.16 : 0.08)))
                }
                .buttonStyle(.plain)
                .onHover { model.chipHover = $0 }
                .help("Click to cycle speed; scroll to fine-tune")
                .transition(.opacity)

                Button { model.showVoices.toggle() } label: { Image(systemName: "person.wave.2") }
                    .popover(isPresented: $model.showVoices, arrowEdge: .bottom) { VoiceListView(speaker: speaker) }
                    .help("Voice")
                    .transition(.opacity)

                Button(action: onClose) { Image(systemName: "xmark") }
                    .help("Close")
                    .transition(.opacity)
            }
        }
        .buttonStyle(BarButtonStyle())
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { if solidBackdrop { Color(nsColor: .windowBackgroundColor) } else { VisualEffect() } }
        .overlay(alignment: .bottom) { progressBar }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
        .onHover { model.hover($0) }
        .animation(barAnimation(), value: model.expanded)
        .animation(barAnimation(), value: playing)
    }

    private var progressBar: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(Color.primary.opacity(0.45)).frame(width: g.size.width * progress)
            }
        }
        .frame(height: 2)
        .padding(.horizontal, 22)
        .padding(.bottom, 4)
    }
}

// MARK: Controller

final class ControlBarController: ObservableObject {
    static let shared = ControlBarController()
    static let originKey = "controlBarOrigin"
    static let height: CGFloat = 46
    static let collapsedWidth: CGFloat = 280
    static let expandedWidth: CGFloat = 460

    @Published private(set) var isVisible = false
    let model = ControlBarModel()
    private var panel: ControlBarPanel?
    private var speaker: Speaker?
    private var bag = Set<AnyCancellable>()
    private var moveWork: DispatchWorkItem?
    private var ignoreMovesUntil = Date.distantPast
    private var monitors: [Any] = []

    func attach(speaker: Speaker) {
        self.speaker = speaker
        speaker.$isSpeaking.removeDuplicates().filter { $0 }.sink { [weak self] _ in self?.show() }.store(in: &bag)
        model.$expanded.dropFirst().removeDuplicates().sink { [weak self] e in
            DispatchQueue.main.async { self?.resize(expanded: e) }
        }.store(in: &bag)
        installMonitors()
    }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        guard !isVisible, let speaker else { return }
        if panel == nil { buildPanel(speaker) }
        guard let panel else { return }
        isVisible = true
        model.showVoices = false
        model.expanded = true
        model.scheduleCollapse()
        panel.setFrame(frame(expanded: true), display: true)
        panel.orderFrontRegardless()
        let args = CommandLine.arguments
        if args.contains("--show-bar") || args.contains("--debug-speak") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak panel] in
                guard let panel else { return }
                barLog("controlbar: windowNumber=\(panel.windowNumber) isKeyWindow=\(panel.isKeyWindow) appActive=\(NSApp.isActive) visible=\(panel.isVisible) frame=\(NSStringFromRect(panel.frame))")
            }
        }
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    private func close() {
        speaker?.pause()
        hide()
    }

    private func buildPanel(_ speaker: Speaker) {
        let p = ControlBarPanel(size: NSSize(width: Self.collapsedWidth, height: Self.height))
        let host = NSHostingView(rootView: ControlBarView(speaker: speaker, model: model, onClose: { [weak self] in self?.close() }))
        host.sizingOptions = []
        p.contentView = host
        panel = p
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self] _ in
            self?.panelMoved()
        }
    }

    // MARK: Geometry

    private var savedCenter: NSPoint? {
        guard let s = UserDefaults.standard.string(forKey: Self.originKey) else { return nil }
        let pt = NSPointFromString(s)
        return NSScreen.screens.contains { $0.frame.contains(pt) } ? pt : nil
    }

    private func frame(expanded: Bool) -> NSRect {
        let w = expanded ? Self.expandedWidth : Self.collapsedWidth
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let c = savedCenter ?? NSPoint(x: vf.midX, y: vf.minY + 24)
        return clamped(NSRect(x: c.x - w / 2, y: c.y, width: w, height: Self.height))
    }

    private func clamped(_ r: NSRect) -> NSRect {
        let screen = NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        var o = r
        o.origin.x = min(max(o.origin.x, vf.minX), vf.maxX - o.width)
        o.origin.y = min(max(o.origin.y, vf.minY), vf.maxY - o.height)
        return o
    }

    private func resize(expanded: Bool) {
        guard let panel, isVisible else { return }
        let f = panel.frame
        let w = expanded ? Self.expandedWidth : Self.collapsedWidth
        let vf = (panel.screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        var x = f.midX - w / 2                                   // anchor center...
        if abs(f.minX - vf.minX) < 12 { x = f.minX }             // ...or the snapped edge
        else if abs(vf.maxX - f.maxX) < 12 { x = f.maxX - w }
        let target = clamped(NSRect(x: x, y: f.minY, width: w, height: Self.height))
        ignoreMovesUntil = Date().addingTimeInterval(0.5)
        panel.setFrame(target, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func panelMoved() {
        guard Date() > ignoreMovesUntil else { return }
        moveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.dragEnded() }
        moveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    private func dragEnded() {
        guard let panel else { return }
        if NSEvent.pressedMouseButtons != 0 { panelMoved(); return }   // still dragging
        let vf = (panel.screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        var f = panel.frame
        let inset: CGFloat = 8, threshold: CGFloat = 24
        if abs(f.minX - vf.minX) < threshold { f.origin.x = vf.minX + inset }
        else if abs(vf.maxX - f.maxX) < threshold { f.origin.x = vf.maxX - f.width - inset }
        if abs(f.minY - vf.minY) < threshold { f.origin.y = vf.minY + inset }
        else if abs(vf.maxY - f.maxY) < threshold { f.origin.y = vf.maxY - f.height - inset }
        if f != panel.frame {
            ignoreMovesUntil = Date().addingTimeInterval(0.5)
            panel.setFrame(f, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
        UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: f.midX, y: f.minY)), forKey: Self.originKey)
    }

    // MARK: Keyboard and scroll (only while our app is active / pointer over the speed chip)

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, let speaker = self.speaker, self.isVisible, NSApp.isActive,
                  e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  !(NSApp.keyWindow?.firstResponder is NSText) else { return e }
            switch e.keyCode {
            case 49: speaker.togglePlayPause()
            case 123: speaker.back()
            case 124: speaker.forward()
            case 126: speaker.speed = min(2.5, speaker.speed + 0.25)
            case 125: speaker.speed = max(0.5, speaker.speed - 0.25)
            default: return e
            }
            return nil
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, let speaker = self.speaker, self.model.chipHover else { return e }
            let d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.004 : e.scrollingDeltaY * 0.05
            speaker.speed = (min(2.5, max(0.5, speaker.speed + d)) * 100).rounded() / 100
            return nil
        } as Any)
    }
}

// MARK: Offscreen rendering (--render-bar <path>)

@MainActor
func renderControlBar(path: String, speaker: Speaker) {
    speaker.forward(); speaker.forward(); speaker.pause()
    func render(_ scheme: ColorScheme, expanded: Bool, to file: String) {
        let model = ControlBarModel()
        model.expanded = expanded
        let w = expanded ? ControlBarController.expandedWidth : ControlBarController.collapsedWidth
        let view = ControlBarView(speaker: speaker, model: model, solidBackdrop: true)
            .frame(width: w, height: ControlBarController.height)
            .padding(20)
            .background(scheme == .dark ? Color(white: 0.3) : Color(white: 0.8))
            .environment(\.colorScheme, scheme)
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: file))
        }
    }
    render(.light, expanded: true, to: path + "-light.png")
    render(.dark, expanded: true, to: path + "-dark.png")
    render(.light, expanded: false, to: path + "-light-min.png")
}
