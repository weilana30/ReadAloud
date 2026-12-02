import AppKit
import ApplicationServices

/// Firefox (Gecko) specifics for reading web pages. Gecko builds its accessibility tree only when asked (AXEnhancedUserInterface /
/// AXManualAccessibility on the application element); the tree then has full frames for the whole page, including text scrolled out of view.
/// Differences from WebKit: the AXWebArea's own frame is empty (so the page position is read from an anchor element instead), the scroll area has
/// no scroll bar, and posted scroll-wheel events are ignored while Firefox is in the background; arrow-key events posted to the process do scroll
/// it (48 pt per press, animated by Firefox), without activating it or touching the mouse.
enum AXFirefox {
    private static var known: [pid_t: Bool] = [:]
    static func isFirefox(element: AXUIElement) -> Bool { var p: pid_t = 0; AXUIElementGetPid(element, &p); return isFirefox(pid: p) }
    static func isFirefox(pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let k = known[pid] { return k }
        let v = detect(pid); known[pid] = v; return v
    }
    private static func detect(_ pid: pid_t) -> Bool {
        guard let a = NSRunningApplication(processIdentifier: pid) else { return false }
        return (a.bundleIdentifier ?? "").hasPrefix("org.mozilla.firefox") || a.localizedName == "Firefox" || a.executableURL?.lastPathComponent == "firefox"
    }

    // MARK: Accessibility switch (restored when reading stops)

    private static var previous: [pid_t: Bool] = [:]

    /// Turns the AX tree on. The first set call may report "cannot complete" while Gecko starts its accessibility service; the tree appears anyway.
    static func enable(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        if previous[pid] == nil {
            var v: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &v)
            previous[pid] = (v as? Bool) ?? false
        }
        let e = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let m = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        appLog("firefox: accessibility enabled (EUI \(e.rawValue), manual \(m.rawValue))")
    }

    /// Puts AXEnhancedUserInterface back to what it was before we turned it on.
    static func restore() {
        for (pid, was) in previous {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, was ? kCFBooleanTrue : kCFBooleanFalse)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, was ? kCFBooleanTrue : kCFBooleanFalse)
            appLog("firefox: accessibility restored to \(was)")
        }
        previous = [:]
    }

    // MARK: Page position

    /// Gecko's AXWebArea has no frame, so the page position is the y of a text element (any element's y moves with the page). Elements far from the
    /// viewport sometimes cannot be read, so the element is swapped for a readable one when needed; `offset` keeps the reported position continuous.
    /// A layout shift below the element (lazy-loaded images) does not move it: only real scrolling does.
    private static let lock = NSLock()
    private static var cands: [AXUIElement] = []
    private static var el: AXUIElement?
    private static var offset: CGFloat = 0
    private static var lastVirtual: CGFloat?
    private static var logged = Set<String>()
    static func logOnce(_ m: String) { if logged.insert(m).inserted { appLog("firefox: \(m)") } }

    /// Called with the paragraphs of every fetched page: their first text elements are the anchor candidates.
    static func setCandidates(_ paras: [AXChunk]) {
        lock.lock(); defer { lock.unlock() }
        cands = paras.compactMap { $0.parts.first?.el }
        if el == nil { lastVirtual = nil; offset = 0 }
    }

    static func reset() { lock.lock(); cands = []; el = nil; offset = 0; lastVirtual = nil; lock.unlock() }

    /// Position of the page top in screen coordinates (decreases as the page scrolls down), nil when no anchor can be read.
    static func anchorY() -> CGFloat? {
        lock.lock(); defer { lock.unlock() }
        if let e = el, let f = AXTextSource.frame(of: e), f.height > 0 { lastVirtual = f.minY + offset; return lastVirtual }
        if el != nil { appLog("firefox: anchor element unreadable") }
        // Re-anchor on a readable element near the screen (continuity: the new element reports what the old one last did).
        for c in cands.sorted(by: { (AXTextSource.frame(of: $0)?.minY ?? 1e9) < (AXTextSource.frame(of: $1)?.minY ?? 1e9) }) {
            guard let f = AXTextSource.frame(of: c), f.height > 0, f.minY > -1500, f.minY < 3000 else { continue }
            if let lv = lastVirtual { offset = lv - f.minY } else { offset = 0 }
            el = c; lastVirtual = f.minY + offset
            appLog("firefox: anchor switched: new element y \(Int(f.minY)), offset \(Int(offset)), virtual \(Int(lastVirtual ?? 0)), candidates \(cands.count)")
            return lastVirtual
        }
        return nil
    }

    // MARK: Scrolling

    static let pointsPerKey: CGFloat = 48   // measured: one arrow-key press scrolls 48 pt

    /// Whole key presses worth `px` points (positive: page down), rounded toward zero so a command never overshoots.
    static func keys(for px: CGFloat) -> Int { Int((px / pointsPerKey).rounded(.towardZero)) }

    /// Posts `n` arrow-key presses (n > 0 down, n < 0 up) to the process; Firefox animates the scroll itself.
    static func post(keys n: Int, pid: pid_t) {
        let key: CGKeyCode = n > 0 ? 125 : 126
        for _ in 0..<abs(n) { Reader.postKey(key, pid: pid); Thread.sleep(forTimeInterval: 0.016) }
    }
}
