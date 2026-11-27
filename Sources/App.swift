import SwiftUI
import AppKit
import Carbon

private let sampleText = """
Welcome to Read Aloud. This is a short paragraph used to test sentence by sentence playback. \
Each sentence is queued as its own utterance, so skipping back and forward is easy. \
You can change the voice or the speed while it is reading. \
The new settings take effect from the next sentence. \
Premium voices sound the most natural, if you have downloaded them. \
That is the end of the sample.
"""

@main
struct ReadAloudApp: App {
    @StateObject private var speaker: Speaker

    init() {
        let s = Speaker()
        _speaker = StateObject(wrappedValue: s)
        let args = CommandLine.arguments
        ControlBarController.shared.attach(speaker: s)
        AXTextSource.startTracking()
        Reader.shared.speaker = s
        HotKeys.shared.register()
        appLog("launch: AXIsProcessTrusted=\(AXTextSource.isTrusted(prompt: false)) screenRecording=\(CGPreflightScreenCaptureAccess())")
        if args.contains("--dump-selection") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                let t = AXTextSource.selectedText()
                appLog("dump-selection: \(t ?? "<nil>")")
                print(t ?? "<nil>"); fflush(stdout); exit(0)
            }
        }
        if let i = args.firstIndex(of: "--dump-ax"), i + 1 < args.count {
            let name = args[i + 1]
            DispatchQueue.global().async {
                guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) else {
                    print("app not running: \(name)"); exit(1)
                }
                let chunks = AXTextSource.visibleText(pid: app.processIdentifier, windowTitle: nil, windowFrame: nil)
                print("trusted=\(AXTextSource.isTrusted(prompt: false)) chunks=\(chunks.count)")
                for c in chunks { print("\(NSStringFromRect(c.frame))\t\(c.text)") }
                fflush(stdout); exit(0)
            }
        }
        if let i = args.firstIndex(of: "--render-bar"), i + 1 < args.count {
            let path = args[i + 1]
            DispatchQueue.main.async { s.load(text: sampleText); renderControlBar(path: path, speaker: s); exit(0) }
        } else {
            if args.contains("--show-bar") { DispatchQueue.main.async { ControlBarController.shared.show() } }
            if args.contains("--debug-speak") {
                DispatchQueue.main.async { s.load(text: sampleText); s.play(); ControlBarController.shared.show() }
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(speaker: speaker)
        } label: {
            Image(systemName: "waveform")
        }
        .menuBarExtraStyle(.window)
    }
}

func appLog(_ m: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ReadAloud.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(m)\n"
    guard let d = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: url) }
}

/// Read selection / read visible window logic, shared by the hotkey and the popover button.
final class Reader {
    static let shared = Reader()
    weak var speaker: Speaker?

    func readSelection() {
        guard let speaker else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var text = AXTextSource.selectedText()
            var source = "selection"
            if text == nil, let app = AXTextSource.targetApp() {
                let chunks = AXTextSource.visibleText(pid: app.processIdentifier, windowTitle: nil, windowFrame: nil)
                if !chunks.isEmpty { text = chunks.map(\.text).joined(separator: "\n"); source = "visible text" }
            }
            DispatchQueue.main.async {
                if let text {
                    appLog("read \(source): \(text.count) chars")
                    speaker.load(text: text); speaker.play(); ControlBarController.shared.show()
                } else {
                    // TODO(M4): fall back to OCR of the frontmost window (OCRTextSource) when AX exposes nothing.
                    speaker.statusMessage = "Nothing to read here"
                    appLog("read: nothing found (trusted=\(AXTextSource.isTrusted(prompt: false)))")
                }
            }
        }
    }
}

/// Global hotkeys via Carbon. Read selection: ⌥⎋. Play/pause: ⌃⌥Space (⌥⇧Space is easily hit while typing).
final class HotKeys {
    static let shared = HotKeys()
    private var refs: [EventHotKeyRef?] = []

    func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            DispatchQueue.main.async {
                switch id.id {
                case 1: Reader.shared.readSelection()
                case 2: Reader.shared.speaker?.togglePlayPause()
                default: break
                }
            }
            return noErr
        }, 1, &spec, nil, nil)
        add(id: 1, key: UInt32(kVK_Escape), mods: UInt32(optionKey))
        add(id: 2, key: UInt32(kVK_Space), mods: UInt32(controlKey | optionKey))
    }

    private func add(id: UInt32, key: UInt32, mods: UInt32) {
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(key, mods, EventHotKeyID(signature: OSType(0x5241_4C44), id: id),
                                     GetApplicationEventTarget(), 0, &ref)
        appLog("hotkey \(id) register status=\(st)")
        refs.append(ref)
    }
}

final class PermissionsModel: ObservableObject {
    @Published var accessibility = AXTextSource.isTrusted(prompt: false)
    @Published var screenRecording = CGPreflightScreenCaptureAccess()
    private var timer: Timer?

    func refresh() {
        accessibility = AXTextSource.isTrusted(prompt: false)
        screenRecording = CGPreflightScreenCaptureAccess()
    }
    func startPolling() {
        refresh(); timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() { timer?.invalidate(); timer = nil }

    func requestAccessibility() {
        _ = AXTextSource.isTrusted(prompt: true)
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

struct PopoverView: View {
    @StateObject private var perms = PermissionsModel()
    @ObservedObject var speaker: Speaker
    @ObservedObject private var bar = ControlBarController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Read Aloud").font(.headline)
            Text(speaker.status).font(.subheadline).foregroundStyle(.secondary)

            Picker("Voice", selection: $speaker.voiceID) {
                ForEach(speaker.voiceGroups) { group in
                    Section(group.title) {
                        ForEach(group.voices) { v in
                            Text("\(v.name) (\(v.quality))").tag(v.id)
                        }
                    }
                }
            }

            HStack {
                Text("Speed")
                Slider(value: $speaker.speed, in: 0.5...2.5, step: 0.05)
                Text(String(format: "%.1f×", speaker.speed)).monospacedDigit().frame(width: 40, alignment: .trailing)
            }

            HStack(spacing: 16) {
                Spacer()
                Button { speaker.back() } label: { Image(systemName: "backward.fill") }
                Button { speaker.togglePlayPause() } label: {
                    Image(systemName: speaker.isSpeaking && !speaker.isPaused ? "pause.fill" : "play.fill")
                }
                Button { speaker.forward() } label: { Image(systemName: "forward.fill") }
                Spacer()
            }
            .buttonStyle(.borderless)
            .imageScale(.large)

            Button("Read selection  (⌥⎋)") { Reader.shared.readSelection() }
                .controlSize(.small)

            if !perms.accessibility || !perms.screenRecording {
                Divider()
                Text("Permissions…").font(.subheadline.bold())
                if !perms.accessibility {
                    Text("Accessibility is needed to read selected text and window contents.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Grant Accessibility…") { perms.requestAccessibility() }.controlSize(.small)
                }
                if !perms.screenRecording {
                    Text("Screen Recording is needed to read text from images (OCR).")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Grant Screen Recording…") { perms.requestScreenRecording() }.controlSize(.small)
                }
                Divider()
            }

            Button(bar.isVisible ? "Hide control bar" : "Show control bar") { bar.toggle() }
                .controlSize(.small)

            HStack {
                Button("Preview voice") { speaker.preview() }
                Button("Debug: read sample") { speaker.load(text: sampleText); speaker.play() }
            }
            .controlSize(.small)

            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        .padding(12)
        .frame(width: 300)
        .onAppear { perms.startPolling() }
        .onDisappear { perms.stopPolling() }
    }
}
