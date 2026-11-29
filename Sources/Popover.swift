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

private struct PrimaryButton: View {
    let symbol: String, title: String
    var prominent = true
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(prominent ? Color.white : Color.accentColor)
            .frame(maxWidth: .infinity).frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(prominent ? Color.accentColor.opacity(hover ? 0.85 : 1) : Color.accentColor.opacity(hover ? 0.2 : 0.12)))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(uiAnimation()) { hover = h } }
        .accessibilityLabel(title)
    }
}

struct PopoverView: View {
    @StateObject private var perms = PermissionsModel.shared
    @ObservedObject var speaker: Speaker
    @ObservedObject private var reader = Reader.shared
    @ObservedObject private var highlight = Highlight.shared
    @ObservedObject private var clickJump = ClickJump.shared
    var demo = false                    // offscreen rendering: solid background, plain stand-ins for system menus
    @State private var loginOn = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?
    @State private var gearHover = false
    @State private var quitHover = false

    private var playing: Bool { speaker.isSpeaking && !speaker.isPaused }
    private var loaded: Bool { speaker.isSpeaking || speaker.isPaused }
    private var progress: Double { speaker.sentenceCount > 0 ? Double(speaker.currentIndex + 1) / Double(speaker.sentenceCount) : 0 }
    private var voiceChoices: [VoiceInfo] {
        speaker.voices.contains { $0.id.hasPrefix("kokoro:") || $0.id.hasPrefix("mlx:") } ? speaker.voices : VoiceCuration.top(speaker.voices, selected: speaker.voiceID)
    }
    private var currentVoice: VoiceInfo? { voiceChoices.first { $0.id == speaker.voiceID } }
    private var robotic: Bool { !voiceChoices.contains { $0.qualityRank >= 2 } }

    private var headline: String {
        if let n = speaker.notice { return n }
        if speaker.isPaused { return "Paused" }
        if speaker.isSpeaking {
            guard let app = reader.readingApp else { return "Reading selection" }
            return "Reading \(app)" + (reader.pageNo.map { " — page \($0)" } ?? "")
        }
        return speaker.statusMessage ?? "Ready"
    }
    private var problem: Bool { speaker.notice != nil || (!speaker.isSpeaking && speaker.statusMessage != nil && !headline.hasPrefix("Reading")) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if loaded { nowPlaying.padding(.top, 8) }
            PrimaryButton(symbol: loaded ? "macwindow" : "play.circle.fill",
                          title: loaded ? "Read another window…" : "Start reading", prominent: !loaded, action: start)
                .padding(.top, 10)
            Text("⌥Esc read selection · ⌃⌥←/→ paragraph · ⌥-click jump").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity).padding(.top, 6)
            Divider().padding(.vertical, 8)
            voiceRow
            if robotic {
                Button(action: Self.openVoiceSettings) {
                    Text("These voices sound robotic. Get natural ones free\u{00A0}→").font(.system(size: 11)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain).padding(.horizontal, 8).padding(.bottom, 4)
            }
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.33percent").frame(width: 18).foregroundStyle(.secondary)
                SpeedSlider(value: $speaker.speed)
                Text(String(format: "%.2f×", speaker.speed)).font(.system(size: 12)).monospacedDigit().frame(width: 44, alignment: .trailing)
            }
            .padding(.horizontal, 8).frame(height: 28)
            if demo || perms.missing { permissions }
            if let loginMessage {
                Text(loginMessage).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 4)
            }
            footer
        }
        .padding(10)
        .frame(width: 300)
        .background { if demo { Color(nsColor: .windowBackgroundColor) } }
        .onAppear {
            perms.startPolling(); reader.refreshQuickApps(); loginOn = SMAppService.mainApp.status == .enabled
            if !demo { speaker.reloadVoices(reason: "popover appeared") }
            if !demo, !VoiceCuration.ranked(speaker.voices).contains(where: { $0.id == speaker.voiceID }),
               let best = VoiceCuration.ranked(speaker.voices).first { speaker.voiceID = best.id }
        }
        .onDisappear { perms.stopPolling() }
    }

    private func start() {
        // Close the popover first so the window picker (and the target window) are not covered by it.
        appLog("start reading: button clicked")
        StatusController.shared.close()
        speaker.warmUp()      // load the selected MLX/Kokoro engine while the window picker is open
        Reader.shared.readWindowPicker()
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
        }
        .padding(.horizontal, 8).padding(.top, 2)
    }

    /// Reading state: the sentence being spoken (spoken word in the accent color), thin progress line, and the controls.
    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(speaker.currentSentence.isEmpty ? AttributedString("…") : ControlBarView.attributedCaption(speaker.currentSentence, word: speaker.currentWordRange, maxChars: 40))
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(Color.primary.opacity(0.45)).frame(width: g.size.width * progress)
                }
            }
            .frame(height: 2)
            HStack(spacing: 2) {
                TransportButton(symbol: "backward.fill", label: "Previous paragraph") { speaker.previousParagraph() }
                TransportButton(symbol: playing ? "pause.fill" : "play.fill", label: playing ? "Pause" : "Play") { speaker.togglePlayPause() }
                TransportButton(symbol: "forward.fill", label: "Next paragraph") { speaker.nextParagraph() }
                Spacer(minLength: 4)
                if reader.isBookLike {
                    TransportButton(symbol: "book.pages", label: "Turn pages automatically", on: reader.autoTurnPages) { reader.autoTurnPages.toggle() }
                }
                TransportButton(symbol: "cursorarrow.click", label: "Click to jump", on: clickJump.mode) { clickJump.mode.toggle() }
                TransportButton(symbol: "stop.fill", label: "Stop") { ControlBarController.shared.close() }
            }
        }
        .padding(.horizontal, 8)
    }

    private var voiceLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.wave.2").frame(width: 18).foregroundStyle(.secondary)
            Text(currentVoice.map(VoiceCuration.label) ?? "Voice")
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8).frame(height: 28)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var voiceRow: some View {
        if demo {
            voiceLabel
        } else {
            Menu {
                ForEach(voiceChoices) { v in
                    Button {
                        speaker.voiceID = v.id
                    } label: {
                        if v.id == speaker.voiceID { Label(VoiceCuration.label(v), systemImage: "checkmark") } else { Text(VoiceCuration.label(v)) }
                    }
                }
            } label: { voiceLabel }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
        }
    }

    private var gearIcon: some View {
        Image(systemName: "gearshape").font(.system(size: 13)).foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
            .background(Circle().fill(Color.primary.opacity(gearHover ? 0.12 : 0)))
            .contentShape(Circle())
            .onHover { gearHover = $0 }
    }

    private var footer: some View {
        HStack {
            Spacer()
            if demo {
                gearIcon
            } else {
                Menu {
                    Toggle("Highlight words", isOn: Binding(get: { highlight.enabled }, set: { highlight.enabled = $0 }))
                    Toggle("Dim words already read", isOn: Binding(get: { highlight.dimRead }, set: { highlight.dimRead = $0 }))
                    Toggle("Show orb", isOn: Binding(get: { ControlBarController.shared.enabled }, set: { ControlBarController.shared.enabled = $0 }))
                    Toggle("Keep Mac awake while reading", isOn: Binding(get: { KeepAwake.shared.enabled }, set: { KeepAwake.shared.enabled = $0 }))
                    Toggle("Launch at login", isOn: Binding(get: { loginOn }, set: { setLogin($0) }))
                    Button("Get more natural voices…", action: Self.openVoiceSettings)
                    Divider()
                    Button("Quit Read Aloud") { NSApplication.shared.terminate(nil) }
                } label: { gearIcon }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Settings")
            }
            Image(systemName: "power").font(.system(size: 13)).foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(quitHover ? 0.12 : 0)))
                .contentShape(Circle())
                .onHover { quitHover = $0 }
                .onTapGesture { NSApplication.shared.terminate(nil) }
                .help("Quit Read Aloud")
                .accessibilityLabel("Quit Read Aloud")
                .accessibilityAddTraits(.isButton)
        }
        .padding(.top, 4)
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
    let symbol: String, label: String
    var on: Bool? = nil                 // non-nil: a toggle (accent-filled when on)
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
            .foregroundStyle(on == true ? Color.white : on == false ? Color.secondary : Color.primary)
            .background(Circle().fill(on == true ? Color.accentColor.opacity(hover ? 0.85 : 1) : Color.primary.opacity(hover ? 0.12 : 0)))
            .contentShape(Circle())
            .onHover { hover = $0 }
            .onTapGesture(perform: action)
            .help(label)
            .accessibilityLabel(label).accessibilityAddTraits(.isButton)
            .accessibilityValue(on.map { $0 ? "On" : "Off" } ?? "")
    }
}

// MARK: Offscreen rendering (--render-popover <path>)

@MainActor
func renderPopover(path: String, speaker: Speaker) {
    func render(_ name: String, _ scheme: ColorScheme) {
        let view = PopoverView(speaker: speaker, demo: true)
            .padding(20).background(scheme == .dark ? Color(white: 0.3) : Color(white: 0.8))
            .environment(\.colorScheme, scheme)
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: "\(path)-\(name).png"))
        }
    }
    render("idle-light", .light); render("idle-dark", .dark)
    // Reading state: a book/web page (page-turn toggle), Click to jump on, mid-sentence with the word highlighted.
    speaker.load(text: "Welcome to Read Aloud. This is a short paragraph used to test sentence by sentence playback, with a deliberately long line so the caption has to keep the spoken word in view. Each sentence is queued as its own utterance.")
    speaker.forward(); speaker.pause()
    speaker.currentWordRange = (speaker.currentSentence as NSString).range(of: "caption")
    Reader.shared.debugForceBook()
    ClickJump.shared.mode = true
    render("reading-light", .light); render("reading-dark", .dark)
}
