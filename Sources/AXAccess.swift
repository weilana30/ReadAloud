import AppKit
import ApplicationServices

/// Shared "turn the accessibility tree on" helper for apps that build it only when asked: Gecko (Firefox), Chromium (Chrome, Edge, Brave, ...)
/// and Electron apps (Claude, ChatGPT, ...). The application element's AXManualAccessibility (and, where needed, AXEnhancedUserInterface) are
/// set to true; the values from before are remembered and put back when reading stops.
enum AXAccess {
    enum Kind { case gecko, chromium, electron, other }

    private static let chromium = ["com.google.Chrome", "org.chromium", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser", "com.vivaldi", "com.operasoftware"]
    /// Chat apps whose main content is a conversation transcript (see AXChat).
    static let chatBundles = ["com.anthropic.claudefordesktop", "com.openai.chat", "com.openai.codex", "com.openai.chatgpt"]

    private static let lock = NSLock()
    private static var kinds: [pid_t: Kind] = [:]
    private static var chatPids = Set<pid_t>()

    static func kind(pid: pid_t) -> Kind {
        lock.lock(); defer { lock.unlock() }
        if let k = kinds[pid] { return k }
        let k = detect(pid); kinds[pid] = k; return k
    }

    private static func detect(_ pid: pid_t) -> Kind {
        guard let a = NSRunningApplication(processIdentifier: pid) else { return .other }
        let bid = a.bundleIdentifier ?? ""
        if bid.hasPrefix("org.mozilla.firefox") || a.localizedName == "Firefox" || a.executableURL?.lastPathComponent == "firefox" { return .gecko }
        if chromium.contains(where: { bid.hasPrefix($0) }) { return .chromium }
        if chatBundles.contains(bid) { return .electron }
        if let fw = a.bundleURL?.appendingPathComponent("Contents/Frameworks"),
           let names = try? FileManager.default.contentsOfDirectory(atPath: fw.path), names.contains(where: { $0.hasSuffix("Framework.framework") }) { return .electron }
        return .other
    }

    /// Apps that need the AX tree switched on before a web area exists (everything except WebKit / Safari and native apps).
    static func needsEnable(pid: pid_t) -> Bool { kind(pid: pid) != .other }

    /// A conversation app: recognized by bundle id.
    static func isChatApp(pid: pid_t) -> Bool {
        guard let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return chatBundles.contains(b)
    }

    /// Set by the page extraction for every fetched page: the window currently read shows a conversation (chat app, or a chat site in a browser).
    static func setChat(pid: pid_t, _ on: Bool) { lock.lock(); if on { chatPids.insert(pid) } else { chatPids.remove(pid) }; lock.unlock() }
    static func isChat(pid: pid_t) -> Bool { lock.lock(); defer { lock.unlock() }; return chatPids.contains(pid) }

    // MARK: Switch (restored when reading stops)

    private static var previous: [pid_t: (eui: Bool, manual: Bool)] = [:]

    private static func bool(_ app: AXUIElement, _ name: String) -> Bool {
        var v: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, name as CFString, &v)
        return (v as? Bool) ?? false
    }

    /// Turns the AX tree on. `eui` also sets AXEnhancedUserInterface (always for Gecko; for Chromium / Electron only as a second attempt, since it
    /// has side effects on window animation). The first set call may report "cannot complete" while the app starts its accessibility service;
    /// the tree appears anyway.
    static func enable(pid: pid_t, eui: Bool? = nil) {
        let app = AXUIElementCreateApplication(pid)
        let k = kind(pid: pid)
        lock.lock()
        if previous[pid] == nil { previous[pid] = (bool(app, "AXEnhancedUserInterface"), bool(app, "AXManualAccessibility")) }
        lock.unlock()
        let withEUI = eui ?? (k == .gecko)
        let e = withEUI ? AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue).rawValue : 0
        let m = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        appLog("ax-access: accessibility enabled for \(k) pid \(pid) (EUI \(withEUI ? "\(e)" : "untouched"), manual \(m.rawValue))")
    }

    /// Puts both switches back to what they were before we turned them on.
    static func restore() {
        lock.lock(); let p = previous; previous = [:]; lock.unlock()
        for (pid, was) in p {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, was.eui ? kCFBooleanTrue : kCFBooleanFalse)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, was.manual ? kCFBooleanTrue : kCFBooleanFalse)
            appLog("ax-access: accessibility restored for pid \(pid) (EUI \(was.eui), manual \(was.manual))")
        }
        lock.lock(); chatPids = []; lock.unlock()
    }
}
