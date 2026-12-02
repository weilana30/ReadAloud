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
enum ReadAloudMain {
    static func main() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = ReadAloudAppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}

final class ReadAloudAppDelegate: NSObject, NSApplicationDelegate {
    private var speaker: Speaker?

    override init() {
        super.init()
        _ = OCRTextSource.runDebugIfRequested()   // exits the process when a debug arg is present; must run before UI
        _ = WindowPicker.runDebugIfRequested()    // likewise (--list-windows, --render-picker)
        let s = Speaker()
        speaker = s
        let args = CommandLine.arguments
        StatusController.shared.speaker = s
        if !args.contains("--skip-cb") { ControlBarController.shared.attach(speaker: s) }
        if !args.contains("--skip-cj") { ClickJump.shared.attach(speaker: s) }
        MenuBarIcon.shared.attach(speaker: s)
        KeepAwake.shared.attach(s)
        NowPlaying.shared.attach(speaker: s)
        if args.contains("--debug-remote") { NowPlaying.shared.debugRun() }
        if !args.contains("--skip-hl") { Highlight.shared.attach(speaker: s) }
        if !args.contains("--skip-ax") { AXTextSource.startTracking() }
        Reader.shared.speaker = s
        if !args.contains("--skip-hk") { HotKeys.shared.register() }
        appLog("launch: AXIsProcessTrusted=\(AXTextSource.isTrusted(prompt: false)) screenRecording=\(CGPreflightScreenCaptureAccess())")
        if let i = args.firstIndex(of: "--pdf-dump"), i + 1 < args.count { PDFText.dump(args[i + 1]); exit(0) }
        if args.contains("--selftest-magic") { MagicSelfTest.run() }
        if let i = args.firstIndex(of: "--selftest-magic-real"), i + 1 < args.count { MagicSelfTest.runReal(dir: args[i + 1]) }
        if args.contains("--selftest-align") { exit(WordMapper.selfTestRepeats() ? 0 : 1) }
        if let i = args.firstIndex(of: "--read-app"), i + 1 < args.count {
            let name = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Reader.shared.readApp(named: name) }
        }
        // Debug: --debug-pick "App[:title]" enters "pick start point" mode on that window (as if chosen in the picker);
        // --debug-pickkey "return@6" / "esc@6" posts that key (real synthetic key event).
        if let i = args.firstIndex(of: "--debug-pick"), i + 1 < args.count {
            let spec = args[i + 1].split(separator: ":", maxSplits: 1).map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == spec[0] }),
                      let t = Reader.windowForApp(pid: app.processIdentifier, name: spec[0], bundle: app.bundleIdentifier, titleContains: spec.count > 1 ? spec[1] : nil) else { appLog("debug-pick: no window"); return }
                PickStart.shared.begin(t)
            }
        }
        if let i = args.firstIndex(of: "--debug-pickkey"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                    appLog("debug-pickkey: \(a[0])")
                    for down in [true, false] {
                        let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: a[0] == "esc" ? 53 : 36, keyDown: down)
                        e?.post(tap: .cghidEventTap)
                    }
                }
            }
        }
        // Debug: --debug-optclick "x,y,delaySeconds" posts a synthetic ⌥-click (global top-left coords) from this (permitted) process.
        if let i = args.firstIndex(of: "--debug-optclick"), i + 1 < args.count {
            let v = args[i + 1].split(separator: ",").compactMap { Double($0) }
            if v.count == 3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + v[2]) {
                    let p = CGPoint(x: v[0], y: v[1])
                    appLog("debug-optclick: posting at \(Int(p.x)),\(Int(p.y))")
                    for t in [CGEventType.leftMouseDown, .leftMouseUp] {
                        let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)
                        e?.flags = .maskAlternate; e?.post(tap: .cghidEventTap)
                    }
                }
            }
        }
        // Debug: --debug-click "x,y,delaySeconds;..." posts a synthetic plain click (global top-left coords); --debug-clickmode "on@2,off@9" sets Click-to-jump mode.
        if let i = args.firstIndex(of: "--debug-click"), i + 1 < args.count {
            for item in args[i + 1].split(separator: ";") {
                let v = item.split(separator: ",").compactMap { Double($0) }
                guard v.count == 3 else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + v[2]) {
                    let p = CGPoint(x: v[0], y: v[1])
                    appLog("debug-click: posting at \(Int(p.x)),\(Int(p.y)) mode=\(ClickJump.shared.mode)")
                    CGWarpMouseCursorPosition(CGPoint(x: p.x - 150, y: p.y + 200)); usleep(300_000); CGWarpMouseCursorPosition(p); CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap); usleep(400_000)
                    for t in [CGEventType.leftMouseDown, .leftMouseUp] { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
                }
            }
        }
        if let i = args.firstIndex(of: "--debug-clickword"), i + 1 < args.count {   // "frac@delay,...": click a visible word at its live position
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let f = Double(a[0]), let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { Reader.debugClickWord(frac: f) }
            }
        }
        if let i = args.firstIndex(of: "--debug-wheel"), i + 1 < args.count {   // "px@delay,...": scroll the target window
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let d = Int32(a[0]), let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { Reader.debugWheel(d) }
            }
        }
        if let i = args.firstIndex(of: "--debug-chat-scroll"), i + 1 < args.count {   // "mode@delay,...": see Reader.debugChatScroll
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { Reader.debugChatScroll(String(a[0])) }
            }
        }
        if let i = args.firstIndex(of: "--debug-clickmode"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { ClickJump.shared.mode = a[0] == "on" }
            }
        }
        // Debug: --debug-hotkey "r@3,l@6,rk@9,lk@12" fires next/previous paragraph: r/l through the hotkey handler, rk/lk as real synthetic ⌃⌥→ / ⌃⌥← key events.
        if let i = args.firstIndex(of: "--debug-hotkey"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                    appLog("debug-hotkey: \(a[0])")
                    switch a[0] {
                    case "r": HotKeys.shared.fire(3)
                    case "l": HotKeys.shared.fire(4)
                    default:
                        let key = CGKeyCode(a[0] == "rk" ? kVK_RightArrow : kVK_LeftArrow)
                        for down in [true, false] {
                            let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: key, keyDown: down)
                            e?.flags = [.maskControl, .maskAlternate]; e?.post(tap: .cghidEventTap)
                        }
                    }
                }
            }
        }
        // Debug: --debug-nav "n@1,p@4,t@6" taps next/previous paragraph (t = play/pause) at those seconds.
        if let i = args.firstIndex(of: "--debug-nav"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { appLog("debug-nav: \(a[0])"); switch a[0] { case "n": s.nextParagraph(); case "t": s.togglePlayPause(); default: s.previousParagraph() } }
            }
        }
        // Debug: --debug-speed "1.5@4,1@9" sets the playback speed at those seconds.
        if let i = args.firstIndex(of: "--debug-speed"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let v = Double(a[0]), let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { appLog("debug-speed: \(v)"); s.speed = v }
            }
        }
        // Debug: --debug-voice-switch "phonon/easton@4,qwen3/ryan@9,kokoro:3@14" switches voice mid-read at those seconds.
        if let i = args.firstIndex(of: "--debug-voice-switch"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                let id = a[0].contains("/") ? "mlx:" + a[0].replacingOccurrences(of: "/", with: ":") : String(a[0])
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { appLog("debug-voice-switch: \(id)"); s.voiceID = id }
            }
        }
        // Debug: --debug-voice <id> selects a voice; --debug-preload loads its MLX engine after 1 s (cold-start timing).
        if let i = args.firstIndex(of: "--debug-voice"), i + 1 < args.count { s.voiceID = args[i + 1] }
        if args.contains("--debug-preload") { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { s.warmUp() } }
        SleepWake.shared.attach(speaker: s)
        // Debug: --debug-sleepwake "3,10" simulates sleep->wake (notifications + killed audio engine/helper) at those seconds.
        if let i = args.firstIndex(of: "--debug-sleepwake"), i + 1 < args.count {
            for at in args[i + 1].split(separator: ",").compactMap({ Double($0) }) { DispatchQueue.main.asyncAfter(deadline: .now() + at) { SleepWake.shared.simulate() } }
        }
        SelfTest.configure(args: args, speaker: s)
        if args.contains("--render-book") { Reader.shared.debugForceBook() }
        if let i = args.firstIndex(of: "--debug-close-after"), i + 1 < args.count, let secs = Double(args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
                appLog("debug-close: before: speaker=\(s.status) paused=\(s.isPaused) sentences=\(s.sentenceCount) readingApp=\(Reader.shared.readingApp ?? "nil") target=\(Reader.shared.hasTarget) bar=\(ControlBarController.shared.isVisible)")
                ControlBarController.shared.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    appLog("debug-close: after: status=\(s.status) speaking=\(s.isSpeaking) paused=\(s.isPaused) sentences=\(s.sentenceCount) caption='\(s.currentSentence)' readingApp=\(Reader.shared.readingApp ?? "nil") target=\(Reader.shared.hasTarget) bookLike=\(Reader.shared.isBookLike) bar=\(ControlBarController.shared.isVisible) popoverLoaded=\(s.isSpeaking || s.isPaused)")
                    exit(0)
                }
            }
        }
        if args.contains("--dump-selection") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                let t = AXTextSource.selectedText()
                appLog("dump-selection: \(t ?? "<nil>")")
                print(t ?? "<nil>"); fflush(stdout); exit(0)
            }
        }
        // Debug: --debug-scroll "dy@seconds[,key@seconds]" posts one pixel scroll (or a Page Down key) to Safari's page and logs the page y before/after.
        if let i = args.firstIndex(of: "--debug-scroll"), i + 1 < args.count {
            for step in args[i + 1].split(separator: ",") {
                let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == "Safari" }),
                          let t = Reader.windowForApp(pid: app.processIdentifier, name: "Safari", bundle: nil, titleContains: "Adaptive"),
                          let page = AXTextSource.webPage(pid: t.pid, windowTitle: t.title, windowFrame: t.frame) else { appLog("debug-scroll: no page"); return }
                    let y0 = AXWebContent.webY(page.web) ?? 0
                    if a[0].hasPrefix("ax") {
                        let d = Double(a[0].dropFirst(2)) ?? 0.02
                        let sa = AXTextSource.attr(page.web, kAXParentAttribute) as! AXUIElement
                        let kids = (AXTextSource.attr(sa, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                        for k in kids where AXTextSource.attr(k, kAXRoleAttribute) as? String == "AXScrollBar" {
                            let v = AXTextSource.attr(k, kAXValueAttribute)
                            let o = AXTextSource.attr(k, kAXOrientationAttribute)
                            appLog("debug-scroll: scrollbar value=\(String(describing: v)) orientation=\(String(describing: o)) frame=\(String(describing: AXTextSource.frame(of: k)))")
                            if let n = v as? Double, "\(o as Any)".contains("Vertical") {
                                let r = AXUIElementSetAttributeValue(k, kAXValueAttribute as CFString, NSNumber(value: n + d))
                                appLog("debug-scroll: set value -> \(r.rawValue)")
                            }
                        }
                    } else if a[0] == "key" { Reader.postKey(121, pid: t.pid) } else if a[0] == "home" { Reader.postKey(115, pid: t.pid) } else { Reader.postScroll(Int32(a[0]) ?? 0, at: CGPoint(x: page.viewport.midX, y: page.viewport.midY), pid: t.pid, windowID: t.windowID) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        appLog("debug-scroll \(a[0]): page y \(Int(y0)) -> \(Int(AXWebContent.webY(page.web) ?? 0)) viewport=\(page.viewport)")
                    }
                }
            }
        }
        if let i = args.firstIndex(of: "--debug-track"), i + 1 < args.count { TrackDebug.run(spec: args[i + 1]) }
        if let i = args.firstIndex(of: "--debug-ff-scroll"), i + 1 < args.count { FirefoxDebug.run(spec: args[i + 1]) }
        if let i = args.firstIndex(of: "--dump-tree"), i + 1 < args.count {
            let spec = args[i + 1], out = i + 2 < args.count ? args[i + 2] : nil
            DispatchQueue.global().async { AXDump.run(spec: spec, out: out) }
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
        if let i = args.firstIndex(of: "--render-icon"), i + 1 < args.count {
            let path = args[i + 1]
            DispatchQueue.main.async { renderMenuBarIcons(prefix: path); exit(0) }
        } else if let i = args.firstIndex(of: "--render-popover"), i + 1 < args.count {
            let path = args[i + 1]
            DispatchQueue.main.async { renderPopover(path: path, speaker: s); exit(0) }
        } else if let i = args.firstIndex(of: "--render-bar"), i + 1 < args.count {
            let path = args[i + 1]
            DispatchQueue.main.async { s.load(text: sampleText); renderControlBar(path: path, speaker: s); exit(0) }
        } else {
            if args.contains("--show-bar") { DispatchQueue.main.async { ControlBarController.shared.show(force: true) } }
            if args.contains("--debug-speak") || args.contains("--debug-drag") {
                DispatchQueue.main.async { s.load(text: sampleText); s.play(); ControlBarController.shared.show(force: true) }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        StatusController.shared.install()
    }
}

func appLog(_ m: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ReadAloud.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(m)\n"
    guard let d = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: url) }
}

/// Global hotkeys via Carbon. Read selection: ⌥⎋. Play/pause: ⌃⌥Space (⌥⇧Space is easily hit while typing). Next / previous paragraph: ⌃⌥→ / ⌃⌥←.
final class HotKeys {
    static let shared = HotKeys()
    private var refs: [EventHotKeyRef?] = []

    func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            DispatchQueue.main.async { HotKeys.shared.fire(id.id) }
            return noErr
        }, 1, &spec, nil, nil)
        add(id: 1, key: UInt32(kVK_Escape), mods: UInt32(optionKey))
        add(id: 2, key: UInt32(kVK_Space), mods: UInt32(controlKey | optionKey))
        add(id: 3, key: UInt32(kVK_RightArrow), mods: UInt32(controlKey | optionKey))
        add(id: 4, key: UInt32(kVK_LeftArrow), mods: UInt32(controlKey | optionKey))
    }

    /// Re-registers the global hotkeys (protects against the system dropping them across sleep).
    func reregister() {
        for r in refs { if let r { UnregisterEventHotKey(r) } }
        refs = []
        add(id: 1, key: UInt32(kVK_Escape), mods: UInt32(optionKey))
        add(id: 2, key: UInt32(kVK_Space), mods: UInt32(controlKey | optionKey))
        add(id: 3, key: UInt32(kVK_RightArrow), mods: UInt32(controlKey | optionKey))
        add(id: 4, key: UInt32(kVK_LeftArrow), mods: UInt32(controlKey | optionKey))
    }

    func fire(_ id: UInt32) {
        appLog("hotkey fired: \(id)")
        switch id {
        case 1: Reader.shared.readSelection()
        case 2: Reader.shared.speaker?.togglePlayPause()
        case 3: Reader.shared.speaker?.nextParagraph()
        case 4: Reader.shared.speaker?.previousParagraph()
        default: break
        }
    }

    private func add(id: UInt32, key: UInt32, mods: UInt32) {
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(key, mods, EventHotKeyID(signature: OSType(0x5241_4C44), id: id),
                                     GetApplicationEventTarget(), 0, &ref)
        appLog("hotkey \(id) register status=\(st)")
        refs.append(ref)
    }
}
