import AppKit
import ApplicationServices

struct AXChunk {
    let text: String
    let frame: CGRect   // global screen coordinates, top-left origin
    var parts: [AXPart] = []
}

/// One AX element's text inside a chunk; `el` is set only where kAXBoundsForRange may work.
struct AXPart {
    let el: AXUIElement?
    let text: String
    let offset: Int     // UTF-16 offset of `text` inside the element's own value (leading whitespace trimmed)
    let frame: CGRect
    var skip: [NSRange] = []   // UTF-16 ranges of `text` that are not spoken (citation markers); kept out of the highlight word list
}

enum AXTextSource {
    // MARK: Trust

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    // MARK: Frontmost app tracking (so the popover being active doesn't hide the real target)

    private static var lastExternal: NSRunningApplication?
    private static var observer: NSObjectProtocol?

    static func startTracking() {
        guard observer == nil else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != me { lastExternal = f }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               a.processIdentifier != me { lastExternal = a }
        }
    }

    static func targetApp() -> NSRunningApplication? {
        let me = ProcessInfo.processInfo.processIdentifier
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != me { return f }
        return lastExternal
    }

    // MARK: Selection

    static func selectedText() -> String? {
        guard let app = targetApp() else { return nil }
        if let t = axSelectedText(pid: app.processIdentifier) { return t }
        return copyFallback(app: app)
    }

    private static func axSelectedText(pid: pid_t) -> String? {
        guard isTrusted(prompt: false) else { return nil }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.5)
        guard let focused = attr(el, kAXFocusedUIElementAttribute) else { return nil }
        let f = focused as! AXUIElement
        guard let s = attr(f, kAXSelectedTextAttribute) as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Simulates ⌘C in the target app, reads the pasteboard, then restores the previous contents. Blocks up to ~0.6 s; call off the main thread.
    private static func copyFallback(app: NSRunningApplication) -> String? {
        guard isTrusted(prompt: false) else { return nil }   // posting events needs Accessibility
        let pb = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
        let before = pb.changeCount
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true)   // 8 = "c"
        let up = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false)
        down?.flags = .maskCommand; up?.flags = .maskCommand
        down?.postToPid(app.processIdentifier); up?.postToPid(app.processIdentifier)

        var result: String?
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.05)
            if pb.changeCount != before { result = pb.string(forType: .string); break }
        }
        if pb.changeCount != before {
            pb.clearContents()
            let items = saved.map { entries -> NSPasteboardItem in
                let it = NSPasteboardItem()
                for (t, d) in entries { it.setData(d, forType: t) }
                return it
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
        let t = result?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty ?? true) ? nil : t
    }

    // MARK: Visible text

    static func visibleText(pid: pid_t, windowTitle: String?, windowFrame: CGRect?) -> [AXChunk] {
        guard isTrusted(prompt: false) else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let window = findWindow(app: app, title: windowTitle, frame: windowFrame),
              let wf = frame(of: window) else { return [] }

        var raw: [AXChunk] = []
        var visited = 0
        walk(window, depth: 0, clip: wf, inWeb: false, visited: &visited, out: &raw)

        var chunks = raw.filter { $0.frame.intersects(wf) && $0.frame.height > 0 && !isPageChrome($0.text) && $0.text != windowTitle }
        chunks.sort { a, b in
            if abs(a.frame.minY - b.frame.minY) > 4 { return a.frame.minY < b.frame.minY }
            return a.frame.minX < b.frame.minX
        }
        // Start at the first chunk whose top is inside the visible area.
        if let i = chunks.firstIndex(where: { $0.frame.minY >= wf.minY }) { chunks = Array(chunks[i...]) }
        return mergeLines(chunks)
    }

    /// Text just below the visible area (about one screen's worth), read from the AX tree before the page is scrolled.
    /// Only chunks that start at or beyond the window's bottom edge are returned, so nothing overlaps the visible text.
    static func textBelowVisible(pid: pid_t, windowTitle: String?, windowFrame: CGRect?) -> [AXChunk] {
        guard isTrusted(prompt: false) else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let window = findWindow(app: app, title: windowTitle, frame: windowFrame), let wf = frame(of: window) else { return [] }
        let ext = wf.height
        let big = CGRect(x: wf.minX, y: wf.minY, width: wf.width, height: wf.height + ext)
        var raw: [AXChunk] = [], visited = 0
        walk(window, depth: 0, clip: big, inWeb: false, ext: ext, limit: 12000, visited: &visited, out: &raw)
        var chunks = raw.filter { $0.frame.minY >= wf.maxY - 1 && $0.frame.height > 0 && $0.frame.intersects(big) && !isPageChrome($0.text) && $0.text != windowTitle }
        chunks.sort { a, b in abs(a.frame.minY - b.frame.minY) > 4 ? a.frame.minY < b.frame.minY : a.frame.minX < b.frame.minX }
        return mergeLines(chunks)
    }

    /// The page of a browser window (nil when the window has no web area).
    static func webPage(pid: pid_t, windowTitle: String?, windowFrame: CGRect?) -> AXWebContent.Page? {
        guard isTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let window = findWindow(app: app, title: windowTitle, frame: windowFrame) else { return nil }
        return AXWebContent.page(window: window)
    }

    /// Preview's title-bar subtitle ("<file>.pdf Page 2 of 8") shows up in the AX tree as text; it is not page content.
    static func isPageChrome(_ t: String) -> Bool {
        t.count < 140 && t.range(of: #"(^|\s)Page\s+\d+\s+of\s+\d+$"#, options: .regularExpression) != nil
    }

    /// Set by `--read-app "App:title"`: a window that matches neither by title nor by frame is an error, not the focused window.
    static var strictWindow = false
    /// With `strictWindow`: the window's AX title must contain this (pinned when the read started), whatever the target's refreshed title says.
    static var strictTitle: String?

    static func findWindow(app: AXUIElement, title: String?, frame f: CGRect?) -> AXUIElement? {
        let wins = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if strictWindow, let st = strictTitle { return wins.first { (attr($0, kAXTitleAttribute) as? String ?? "").contains(st) } }
        if let title, !title.isEmpty, let w = wins.first(where: { attr($0, kAXTitleAttribute) as? String == title }) { return w }
        if let f, let w = wins.first(where: { win in
            guard let r = frame(of: win) else { return false }
            return abs(r.minX - f.minX) < 3 && abs(r.minY - f.minY) < 3 && abs(r.width - f.width) < 3 && abs(r.height - f.height) < 3
        }) { return w }
        if strictWindow { return nil }   // --read-app with a title: never fall back to another (the user's own) window
        if let w = attr(app, kAXFocusedWindowAttribute) { return (w as! AXUIElement) }
        return wins.first
    }

    private static func walk(_ el: AXUIElement, depth: Int, clip: CGRect, inWeb: Bool, ext: CGFloat = 0, limit: Int = 5000,
                             visited: inout Int, out: inout [AXChunk]) {
        guard depth < 40, visited < limit else { return }
        visited += 1
        let role = attr(el, kAXRoleAttribute) as? String ?? ""
        let f = frame(of: el)
        var clip = clip
        var inWeb = inWeb
        if role == "AXWebArea" { inWeb = true }
        if role == "AXScrollArea" || role == "AXWebArea", let f { clip = clip.intersection(CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height + ext)) }
        if let f, !f.isEmpty, !f.intersects(clip) { return }   // entirely scrolled/clipped away; skip subtree

        var text: String?
        switch role {
        case "AXStaticText", "AXTextArea", "AXTextField":
            text = attr(el, kAXValueAttribute) as? String
            if (text ?? "").isEmpty, role == "AXStaticText" { text = attr(el, kAXTitleAttribute) as? String }
        case "AXHeading", "AXLink":
            if inWeb { text = attr(el, kAXTitleAttribute) as? String }
        default: break
        }
        if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, let f {
            let boundsOK = role == "AXStaticText" || role == "AXTextArea" || role == "AXTextField"
            let off = boundsOK ? ((text ?? "") as NSString).range(of: t).location : 0
            out.append(AXChunk(text: t, frame: f, parts: [AXPart(el: boundsOK ? el : nil, text: t, offset: max(0, off), frame: f)]))
            // Heading/link titles usually duplicate their static-text children; don't descend into them.
            if role == "AXHeading" || role == "AXLink" { return }
        }
        guard let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] else { return }
        for k in kids {
            if visited >= limit { break }
            walk(k, depth: depth + 1, clip: clip, inWeb: inWeb, ext: ext, limit: limit, visited: &visited, out: &out)
        }
    }

    /// Joins chunks that sit on the same line into one paragraph chunk; separate lines stay separate chunks.
    private static func mergeLines(_ chunks: [AXChunk]) -> [AXChunk] {
        var out: [AXChunk] = []
        for c in chunks {
            if let last = out.last, abs(last.frame.midY - c.frame.midY) < min(last.frame.height, c.frame.height) / 2,
               c.frame.minX >= last.frame.minX {
                out[out.count - 1] = AXChunk(text: last.text + " " + c.text, frame: last.frame.union(c.frame), parts: last.parts + c.parts)
            } else {
                out.append(c)
            }
        }
        return out
    }

    /// Flat word list (reading order) for the chunks; rects are resolved lazily per sentence via WordMapper.
    static func words(of chunks: [AXChunk]) -> [SourceWord] {
        chunks.flatMap { $0.parts.flatMap { p -> [SourceWord] in
            let w = WordMapper.sourceWords(p.text, offset: p.offset, ax: p.el, fallback: p.frame)
            return p.skip.isEmpty ? w : w.filter { x in !p.skip.contains { NSIntersectionRange($0, x.range).length > 0 } }
        } }
    }

    // MARK: Book text (Kindle: one AX element holds the text of the visible spread)

    /// The element with the longest AXValue string in the window (breadth-first, shallow trees only). Kindle (Catalyst) exposes a single
    /// generic element whose value is exactly the text of the visible page(s), in reading order, columns included.
    static func largestValueElement(pid: pid_t, windowTitle: String?, windowFrame: CGRect?) -> (el: AXUIElement, text: String)? {
        guard isTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let window = findWindow(app: app, title: windowTitle, frame: windowFrame) else { return nil }
        var queue: [(AXUIElement, Int)] = [(window, 0)], i = 0
        var best: (AXUIElement, String)?
        while i < queue.count, i < 400 {
            let (el, d) = queue[i]; i += 1
            if let s = attr(el, kAXValueAttribute) as? String, s.utf16.count > (best?.1.utf16.count ?? 0) { best = (el, s) }
            if d < 14, let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] { queue += kids.map { ($0, d + 1) } }
        }
        return best.map { (el: $0.0, text: $0.1) }
    }

    /// Current string value of a known element (nil when the element is gone or has no string value).
    static func stringValue(_ el: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(el, 0.5)
        return attr(el, kAXValueAttribute) as? String
    }

    // MARK: Helpers

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func frame(of el: AXUIElement) -> CGRect? {
        guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
}
