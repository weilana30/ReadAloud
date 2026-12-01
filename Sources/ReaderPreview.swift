import AppKit
import ApplicationServices

/// Preview PDFs as a scrolling document: the PDF view's scroll area holds a document container whose y moves with the scroll position (it plays
/// the part of the browser's AXWebArea), AXPage elements, and static texts with live word boxes. Gives the same `Page` shape as a web page, so the
/// follow-along machinery (continuous scroll, tracking, highlight) works unchanged. Scanned PDFs (no static texts) are not handled here.
enum PreviewScroll {
    static let bundleID = "com.apple.Preview"

    /// Pages further than this many viewport heights from the visible area are not read (large PDFs).
    private static let reach: CGFloat = 4

    static func page(pid: pid_t, windowTitle: String?, windowFrame: CGRect?) -> AXWebContent.Page? {
        guard AXTextSource.isTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let window = AXTextSource.findWindow(app: app, title: windowTitle, frame: windowFrame),
              let (area, container) = findContainer(window, depth: 0), let vp = AXTextSource.frame(of: area) else { return nil }
        var paras: [AXChunk] = []
        for pg in (AXTextSource.attr(container, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            guard AXTextSource.attr(pg, kAXRoleAttribute) as? String == "AXPage", let f = AXTextSource.frame(of: pg) else { continue }
            if f.maxY < vp.minY - reach * vp.height || f.minY > vp.maxY + reach * vp.height { continue }
            var leaves: [AXChunk] = []
            collect(pg, depth: 0, into: &leaves)
            leaves.sort { abs($0.frame.minY - $1.frame.minY) > 4 ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
            paras += merge(leaves)
        }
        let words = paras.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        guard words >= 15 else { return nil }
        return AXWebContent.Page(paras: paras, web: container, viewport: vp)
    }

    /// A PDF chunk read from the file (PDFText): its word boxes are page-frame snapshots. Marks it as a scrolling document (follow-along, tracking)
    /// and records where the page and window were at this moment, so the highlight can shift the static boxes by what the page has moved since.
    static func makeFollowing(_ c: inout Chunk, _ t: ReadTarget) {
        guard c.follow == nil, AXTextSource.isTrusted(prompt: false) else { return }
        let app = AXUIElementCreateApplication(t.pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let window = AXTextSource.findWindow(app: app, title: t.title, frame: t.frame), let (area, container) = findContainer(window, depth: 0),
              let vp = AXTextSource.frame(of: area), let wf = AXTextSource.frame(of: window), let cf = AXTextSource.frame(of: container) else { return }
        c.follow = FollowInfo(web: container, viewport: vp, last: nil)
        c.anchor = ScrollTracker.Sample(rel: cf.minY - wf.minY, origin: wf.origin, size: wf.size, viewport: vp, at: CACurrentMediaTime())
    }

    /// The scroll area that holds the document container, and the container.
    static func findContainer(_ el: AXUIElement, depth: Int) -> (AXUIElement, AXUIElement)? {
        guard depth < 8 else { return nil }
        let role = AXTextSource.attr(el, kAXRoleAttribute) as? String
        let kids = (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        if role == "AXScrollArea" {
            for k in kids where AXTextSource.attr(k, kAXSubroleAttribute) as? String == "AXSharedDocumentContainer" { return (el, k) }
        }
        if role == "AXToolbar" { return nil }
        for k in kids { if let r = findContainer(k, depth: depth + 1) { return r } }
        return nil
    }

    private static func collect(_ el: AXUIElement, depth: Int, into out: inout [AXChunk]) {
        guard depth < 24 else { return }
        if AXTextSource.attr(el, kAXRoleAttribute) as? String == "AXStaticText" {
            guard let raw = AXTextSource.attr(el, kAXValueAttribute) as? String, let f = AXTextSource.frame(of: el), f.height > 0 else { return }
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            let off = (raw as NSString).range(of: t).location
            out.append(AXChunk(text: t, frame: f, parts: [AXPart(el: el, text: t, offset: max(0, off), frame: f)]))
            return
        }
        for k in (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { collect(k, depth: depth + 1, into: &out) }
    }

    /// Pieces on one line (same baseline, left to right) become one paragraph chunk; separate lines stay separate.
    private static func merge(_ chunks: [AXChunk]) -> [AXChunk] {
        var out: [AXChunk] = []
        for c in chunks {
            if let l = out.last, abs(l.frame.midY - c.frame.midY) < min(l.frame.height, c.frame.height) / 2, c.frame.minX >= l.frame.minX {
                out[out.count - 1] = AXChunk(text: l.text + " " + c.text, frame: l.frame.union(c.frame), parts: l.parts + c.parts)
            } else { out.append(c) }
        }
        return out
    }
}
