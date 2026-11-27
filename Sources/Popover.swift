import SwiftUI
import AppKit
import ServiceManagement

final class PermissionsModel: ObservableObject {
    static let shared = PermissionsModel()
    @Published var accessibility = AXTextSource.isTrusted(prompt: false)
    @Published var postEvent = CGPreflightPostEventAccess()     // needed to turn pages
    @Published var screenRecording = CGPreflightScreenCaptureAccess()
    private var timer: Timer?

    var missing: Bool { !accessibility || !postEvent || !screenRecording }

    func refresh() {
        accessibility = AXTextSource.isTrusted(prompt: false)
        postEvent = CGPreflightPostEventAccess()
        screenRecording = CGPreflightScreenCaptureAccess()
    }
    func startPolling() {
        refresh(); timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() { timer?.invalidate(); timer = nil }

    func requestAccessibility() {
        _ = AXTextSource.isTrusted(prompt: true)
        _ = CGRequestPostEventAccess()
        open("Privacy_Accessibility")
    }
    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        open("Privacy_ScreenCapture")
    }
    private func open(_ pane: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}

// MARK: Plain-view building blocks (system controls do not render offscreen)

private struct Row: View {
    let symbol: String
    let title: String
    var trailing: String?
    var tint: Color = .primary
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(tint == .primary ? Color.secondary : tint)
            Text(title)
            Spacer(minLength: 4)
            if let trailing { Text(trailing).foregroundStyle(.secondary) }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8).frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hover ? 0.09 : 0)))
        .contentShape(Rectangle())
        .onHover { h in withAnimation(uiAnimation()) { hover = h } }
        .onTapGesture(perform: action)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }
}

private struct SwitchRow: View {
    let symbol: String
    let title: String
    let isOn: Bool
    let set: (Bool) -> Void
    var body: some View {
        Row(symbol: symbol, title: title, action: { set(!isOn) })
            .overlay(alignment: .trailing) {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? Color.accentColor : Color.primary.opacity(0.2))
                    Circle().fill(Color.white).padding(2).shadow(radius: 0.5)
                }
                .frame(width: 30, height: 18).padding(.trailing, 8).allowsHitTesting(false)
                .animation(uiAnimation(), value: isOn)
            }
            .accessibilityValue(isOn ? "On" : "Off")
    }
}

private struct SpeedSlider: View {
    @Binding var value: Double
    var body: some View {
        GeometryReader { g in
            let f = (value - 0.5) / 2.0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.15)).frame(height: 4)
                Capsule().fill(Color.accentColor).frame(width: max(4, g.size.width * f), height: 4)
                Circle().fill(Color.white).shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5).frame(width: 16, height: 16)
                    .offset(x: (g.size.width - 16) * f)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                let t = min(1, max(0, d.location.x / g.size.width))
                value = ((0.5 + t * 2.0) / 0.05).rounded() * 0.05
            })
        }
        .frame(height: 22)
        .accessibilityElement().accessibilityLabel("Speed").accessibilityValue(String(format: "%.2f times", value))
        .accessibilityAdjustableAction { dir in value = min(2.5, max(0.5, value + (dir == .increment ? 0.05 : -0.05))) }
    }
}

private struct SectionLabel: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6)
            .foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 2)
    }
}

// MARK: Popover

struct PopoverView: View {
    @StateObject private var perms = PermissionsModel.shared
    @ObservedObject var speaker: Speaker
    @ObservedObject private var bar = ControlBarController.shared
    @ObservedObject private var reader = Reader.shared
    @ObservedObject private var highlight = Highlight.shared
    var demo = false                    // offscreen rendering: fake quick apps, forced voice tip, solid background
    @State private var showVoices = false
    @State private var loginOn = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?

    private var playing: Bool { speaker.isSpeaking && !speaker.isPaused }
    private var apps: [String] { demo ? ["Kindle", "Preview"] : reader.quickApps.map(\.appName) }
    private var currentVoice: VoiceInfo? { speaker.voices.first { $0.id == speaker.voiceID } }

    private var headline: String {
        if let n = speaker.notice { return n }
        if speaker.isPaused { return "Paused" }
        if speaker.isSpeaking {
            guard let app = reader.readingApp else { return "Reading selection" }
            return "Reading \(app)" + (reader.pageNo.map { " — page \($0)" } ?? "")
        }
        return speaker.statusMessage ?? "Idle"
    }
    private var problem: Bool { speaker.notice != nil || (!speaker.isSpeaking && speaker.statusMessage != nil && !headline.hasPrefix("Reading")) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().padding(.vertical, 8)
            SectionLabel("Read")
            Row(symbol: "macwindow", title: "Read a window…") { Reader.shared.readWindowPicker() }
            Row(symbol: "text.cursor", title: "Read selection", trailing: "⌥ Esc") { Reader.shared.readSelection() }
            ForEach(Array(apps.enumerated()), id: \.offset) { _, name in
                Row(symbol: "book", title: "Read \(name)") {
                    if let w = reader.quickApps.first(where: { $0.appName == name }) { Reader.shared.read(picked: w) }
                }
            }
            SectionLabel("Voice & speed")
            Row(symbol: "person.wave.2", title: currentVoice?.name ?? "Voice",
                trailing: (currentVoice?.quality ?? "") + (showVoices ? "  ⌃" : "  ⌄")) {
                withAnimation(uiAnimation()) { showVoices.toggle() }
            }
            if showVoices { voiceList }
            if demo || !speaker.hasNaturalVoice { voiceTip }
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.33percent").frame(width: 18).foregroundStyle(.secondary)
                SpeedSlider(value: $speaker.speed)
                Text(String(format: "%.2f×", speaker.speed)).font(.system(size: 12)).monospacedDigit().frame(width: 44, alignment: .trailing)
            }
            .padding(.horizontal, 8).frame(height: 28)
            SectionLabel("Display")
            SwitchRow(symbol: "rectangle.bottomthird.inset.filled", title: "Show control bar", isOn: bar.isVisible) { _ in bar.toggle() }
            SwitchRow(symbol: "highlighter", title: "Highlight sentence", isOn: highlight.enabled) { highlight.enabled = $0 }
            if demo || perms.missing { permissions }
            SectionLabel("App")
            SwitchRow(symbol: "power", title: "Launch at login", isOn: loginOn, set: setLogin)
            if let loginMessage {
                Text(loginMessage).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 2)
            }
            Row(symbol: "xmark.circle", title: "Quit Read Aloud") { NSApplication.shared.terminate(nil) }
        }
        .padding(10)
        .frame(width: 300)
        .background { if demo { Color(nsColor: .windowBackgroundColor) } }
        .onAppear { perms.startPolling(); reader.refreshQuickApps(); loginOn = SMAppService.mainApp.status == .enabled }
        .onDisappear { perms.stopPolling() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Read Aloud").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    Circle().fill(problem ? Color.orange : playing ? Color.green : Color.secondary.opacity(0.5)).frame(width: 6, height: 6)
                    Text(headline).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            transport("backward.fill", "Previous sentence") { speaker.back() }
            transport(playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play") { speaker.togglePlayPause() }
            transport("forward.fill", "Next sentence") { speaker.forward() }
        }
        .padding(.horizontal, 8).padding(.top, 2)
    }

    private func transport(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        TransportButton(symbol: symbol, label: label, action: action)
    }

    private var voiceList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(speaker.voiceGroups) { g in
                    Text(g.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 6).padding(.horizontal, 8)
                    ForEach(g.voices) { v in
                        Row(symbol: v.id == speaker.voiceID ? "checkmark" : "circle.fill", title: v.name, trailing: v.quality,
                            tint: v.id == speaker.voiceID ? .accentColor : .clear) { speaker.voiceID = v.id; speaker.preview() }
                    }
                }
            }
        }
        .frame(height: 180)
    }

    private var voiceTip: some View {
        Row(symbol: "sparkles", title: "Download a natural voice for free", trailing: "↗", action: Self.openVoiceSettings)
    }

    private static func openVoiceSettings() {
        let urls = ["x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent", "x-apple.systempreferences:com.apple.preference.universalaccess"]
        for u in urls { if let url = URL(string: u), NSWorkspace.shared.open(url) { return } }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel("Permissions…")
            if demo || !perms.accessibility || !perms.postEvent {
                Row(symbol: "hand.raised", title: "Grant Accessibility…", tint: .orange) { perms.requestAccessibility() }
                Text("Needed to read selections and window text, and to turn pages.").font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 8)
            }
            if demo || !perms.screenRecording {
                Row(symbol: "rectangle.dashed.badge.record", title: "Grant Screen Recording…", tint: .orange) { perms.requestScreenRecording() }
                Text("Needed to read text from images (OCR).").font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 8)
            }
        }
    }

    private func setLogin(_ on: Bool) {
        loginMessage = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            appLog("launch at login failed: \(error.localizedDescription)")
            loginMessage = "Couldn't change this — login items need a properly signed app."
        }
        let st = SMAppService.mainApp.status
        loginOn = st == .enabled
        if st == .requiresApproval { loginMessage = "Approve Read Aloud in System Settings › Login Items." }
    }
}

private struct TransportButton: View {
    let symbol: String, label: String, action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
            .background(Circle().fill(Color.primary.opacity(hover ? 0.12 : 0)))
            .contentShape(Circle())
            .onHover { hover = $0 }
            .onTapGesture(perform: action)
            .accessibilityLabel(label).accessibilityAddTraits(.isButton)
    }
}

// MARK: Offscreen rendering (--render-popover <path>)

@MainActor
func renderPopover(path: String, speaker: Speaker) {
    for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
        let view = PopoverView(speaker: speaker, demo: true)
            .padding(20).background(scheme == .dark ? Color(white: 0.3) : Color(white: 0.8))
            .environment(\.colorScheme, scheme)
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: "\(path)-\(name).png"))
        }
    }
}
