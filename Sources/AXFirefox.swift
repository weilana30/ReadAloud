import AppKit
import ApplicationServices

/// Firefox (Gecko) specifics for reading web pages. Gecko builds its accessibility tree only when asked (AXEnhancedUserInterface /
/// AXManualAccessibility on the application element); the tree then has full frames for the whole page, including text scrolled out of view.
/// Differences from WebKit: the AXWebArea's own frame is empty (so the page position is read from an anchor element instead), the scroll area has
/// no scroll bar, and posted scroll-wheel events are ignored while Firefox is in the background; arrow-key events posted to the process do scroll
/// it (48 pt per press, animated by Firefox), without activating it or touching the mouse.
enum AXFirefox {
    private static var known: [pid_t: Bool] = [:]
    /// Pages whose position is read from an anchor element instead of the web area's frame: Gecko, and conversations in Chromium / Electron
    /// (the transcript is an inner scroller; the web area never moves).
    static func usesAnchor(pid: pid_t) -> Bool { isFirefox(pid: pid) || AXAccess.isChat(pid: pid) }
    static func usesAnchor(element: AXUIElement) -> Bool { var p: pid_t = 0; AXUIElementGetPid(element, &p); return usesAnchor(pid: p) }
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

    // MARK: Accessibility switch (shared helper: AXAccess)

    static func enable(pid: pid_t) { AXAccess.enable(pid: pid, eui: true) }
    static func restore() { AXAccess.restore() }

    // MARK: Page position

    /// Gecko's AXWebArea has no frame, so the page position is the y of a text element (any element's y moves with the page). Elements far from the
    /// viewport sometimes cannot be read, so the element is swapped for a readable one when needed; `offset` keeps the reported position continuous.
    /// A layout shift below the element (lazy-loaded images) does not move it: only real scrolling does.
    private static let lock = NSLock()
    private static var cands: [AXUIElement] = []
    private static var el: AXUIElement?
    private static var offset: CGFloat = 0
    private static var lastVirtual: CGFloat?
    /// Chromium clips the frames of text scrolled partly out of the transcript (to the scroller's rectangle) and gives text fully outside a
    /// zero height. `clip` is the scroller's element; the anchor must lie fully inside it, and a clipped anchor is read from its free edge.
    private static var clip: AXUIElement?
    private static var anchorH: CGFloat = 0
    private static var logged = Set<String>()
    static func logOnce(_ m: String) { if logged.insert(m).inserted { appLog("firefox: \(m)") } }

    /// Called with the paragraphs of every fetched page: their first text elements are the anchor candidates.
    static func setCandidates(_ paras: [AXChunk]) {
        lock.lock(); defer { lock.unlock() }
        cands = paras.compactMap { $0.parts.first?.el }
        if el == nil { lastVirtual = nil; offset = 0 }
    }

    /// First paragraph anchor in document order that lies fully below (or, `below` false, above) the transcript's visible rectangle.
    static func offscreenCandidate(below: Bool) -> AXUIElement? {
        lock.lock(); defer { lock.unlock() }
        guard let cr = clip.flatMap({ AXTextSource.frame(of: $0) }) else { return nil }
        for c in below ? cands : cands.reversed() {
            guard let f = AXTextSource.frame(of: c), f.height < 1 else { continue }
            if below ? f.minY >= cr.maxY - 2 : f.minY <= cr.minY + 2 { return c }
        }
        return nil
    }

    static func setClip(_ e: AXUIElement?) { lock.lock(); clip = e; lock.unlock() }

    static func reset() { lock.lock(); cands = []; el = nil; offset = 0; lastVirtual = nil; clip = nil; anchorH = 0; lock.unlock() }

    /// Position of the page top in screen coordinates (decreases as the page scrolls down), nil when no anchor can be read.
    static func anchorY() -> CGFloat? {
        lock.lock(); defer { lock.unlock() }
        let cr = clip.flatMap { AXTextSource.frame(of: $0) }
        if let e = el, let f = AXTextSource.frame(of: e), f.height > 0 {
            if let cr, anchorH > 0, f.height < anchorH - 1.5 {   // clipped by the scroller: the edge that touches the clip is not the element's own
                let atTop = abs(f.minY - cr.minY) < 1.5, atBottom = abs(f.maxY - cr.maxY) < 1.5
                if atTop, !atBottom { lastVirtual = f.maxY - anchorH + offset; return lastVirtual }
            }
            lastVirtual = f.minY + offset; return lastVirtual
        }
        if el != nil { appLog("firefox: anchor element unreadable") }
        // Re-anchor on a readable element near the screen (continuity: the new element reports what the old one last did).
        for c in cands.sorted(by: { (AXTextSource.frame(of: $0)?.minY ?? 1e9) < (AXTextSource.frame(of: $1)?.minY ?? 1e9) }) {
            guard let f = AXTextSource.frame(of: c), f.height > 0, f.minY > -1500, f.minY < 3000 else { continue }
            if let cr, !(f.minY > cr.minY + 2 && f.maxY < cr.maxY - 2) { continue }   // only whole (unclipped) elements make a reliable anchor
            if let lv = lastVirtual { offset = lv - f.minY } else { offset = 0 }
            el = c; anchorH = f.height; lastVirtual = f.minY + offset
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
