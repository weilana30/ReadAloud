import AppKit
import ApplicationServices

/// Page content of a browser window (Safari, Chrome, any WebKit/Chromium view): text is taken ONLY from inside the page's AXWebArea,
/// never from the window chrome (toolbar, URL field, tabs, bookmarks). Inside the page the main content is preferred, navigation / banner /
/// footer / complementary landmarks, menus, buttons, figures, cookie banners and link-dense lists are skipped, bracketed citation markers
/// are removed from the spoken text (but stay in the highlight mapping), and reading stops at a "References" heading.
enum AXWebContent {
    /// Stop reading at a "References" / "Bibliography" heading (reference lists are useless when read aloud). Flip to read everything.
    static let stopAtReferences = true
    static let stopHeadings: Set<String> = ["references", "reference", "bibliography", "works cited", "literature cited", "references and notes", "reference list"]

    /// One web page: paragraphs in document order (frames in global screen coordinates, also for text scrolled out of view).
    struct Page {
        var paras: [AXChunk]
        let web: AXUIElement        // AXWebArea: its y moves with the page, so it doubles as the scroll position
        let viewport: CGRect        // visible part of the page (the enclosing scroll area)
        var stoppedAtReferences = false
        var clip: AXUIElement?      // chat: the transcript scroller (its frame is the visible rectangle)
        var chat = false            // a conversation (see AXChat): the viewport is the transcript scroller
    }

    private static let citation = try! NSRegularExpression(pattern: "\\s*\\[\\s*(?:\\d+(?:\\s*[–—\\-,]\\s*\\d+)*)?\\s*\\]")
    /// Section numbers in front of a heading ("2.1 Methods", "3. Results", "IV. Discussion"): the splitter would speak them as a sentence of their own.
    private static let headingNumber = try! NSRegularExpression(pattern: "^\\s*(?:\\d+(?:\\.\\d+)*[.)]?|[IVX]+\\.)\\s+(?=\\p{L})")
    /// Gecko exposes the number of a heading ("1 ", "2.1") as a text leaf of its own, in front of the heading's words.
    private static let headingNumberOnly = try! NSRegularExpression(pattern: "^\\s*(?:\\d+(?:\\.\\d+)*[.)]?|[IVX]+\\.)\\s*$")
    private static let digitsOnly = try! NSRegularExpression(pattern: "^[\\s\\d,.;–—\\-*†‡§]+$")
    private static let limit = 25000

    // MARK: Entry points

    /// The page shown in the window, or nil when the window has no web area (not a browser, or the browser's AX tree is not available).
    static func page(window: AXUIElement) -> Page? {
        var visited = 0
        guard let web = findWebArea(window, depth: 0, visited: &visited), let wf = AXTextSource.frame(of: web) else { return nil }
        var vp = viewport(web: web) ?? wf
        var st = State()
        let tree = AXWebScore.build(web: web)
        let chat = AXChat.isChat(web: web) || (tree.map { AXChat.hasTranscript($0) } ?? false)
        st.chat = chat
        var pid: pid_t = 0; AXUIElementGetPid(web, &pid)
        AXAccess.setChat(pid: pid, chat)
        var clipEl: AXUIElement?
        if let tree {
            let roots = chat ? AXChat.roots(tree) : AXWebScore.contentRoots(tree)
            if chat, let v = AXChat.viewport(roots: roots, web: web) { vp = v.rect; clipEl = v.el; appLog("chat: transcript viewport \(v.rect)") }
            for r in roots { walk(r, block: 0, heading: false, link: false, inList: false, code: false, st: &st) }
        }
        var paras = assemble(st)
        paras = dropSideColumns(paras)
        // Page furniture in front of the title (journal citation line, date, breadcrumb): the article starts at its first heading.
        if !chat, let h = paras.firstIndex(where: { $0.heading }), h > 0, h <= 4, paras[..<h].allSatisfy({ $0.0.text.count < 200 }) {
            appLog("web-content: dropped \(h) paragraph(s) in front of the title '\(paras[h].0.text.prefix(40))'")
            paras = Array(paras[h...])
        }
        var stopped = false
        if !chat, stopAtReferences, let i = paras.firstIndex(where: { isStopHeading($0) }) {
            appLog("web: stopping at heading '\(paras[i].0.text)' (\(paras.count - i) paragraphs after it skipped)")
            paras = Array(paras[..<i]); stopped = true
        }
        appLog("web-content: \(paras.count) paragraphs: " + paras.prefix(40).map { "[" + $0.0.text.split(separator: " ").prefix(4).joined(separator: " ") + ($0.heading ? " (h)" : "") + "]" }.joined(separator: " "))
        if AXFirefox.usesAnchor(element: web) { AXFirefox.setClip(clipEl); AXFirefox.setCandidates(paras.map(\.0)) }
        var page = Page(paras: paras.map(\.0), web: web, viewport: vp, stoppedAtReferences: stopped)
        page.chat = chat; page.clip = clipEl
        return page
    }

    /// Scroll position probe: the page's top edge in screen coordinates (decreases as the page scrolls down).
    static func webY(_ web: AXUIElement) -> CGFloat? {
        if AXFirefox.usesAnchor(element: web) { return AXFirefox.anchorY() }   // Gecko: the web area frame does not move with the page
        return AXTextSource.frame(of: web)?.minY   // Gecko: the web area has no frame; the page's first text element moves with the page instead
    }

    /// The scroll area that contains the web area = the visible page rectangle.
    static func viewport(web: AXUIElement) -> CGRect? {
        guard let p = AXTextSource.attr(web, kAXParentAttribute), AXTextSource.attr(p as! AXUIElement, kAXRoleAttribute) as? String == "AXScrollArea" else { return nil }
        return AXTextSource.frame(of: p as! AXUIElement)
    }

    /// The page's vertical scroll bar (a sibling of the web area inside its scroll area).
    static func verticalScrollBar(web: AXUIElement) -> AXUIElement? {
        guard let p = AXTextSource.attr(web, kAXParentAttribute) else { return nil }
        let kids = (AXTextSource.attr(p as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        return kids.first { AXTextSource.attr($0, kAXRoleAttribute) as? String == "AXScrollBar" && (AXTextSource.attr($0, kAXOrientationAttribute) as? String) == "AXVerticalOrientation" }
    }

    // MARK: Tree search

    private static func findWebArea(_ el: AXUIElement, depth: Int, visited: inout Int) -> AXUIElement? {
        guard depth < 30, visited < 4000 else { return nil }
        visited += 1
        let role = AXTextSource.attr(el, kAXRoleAttribute) as? String ?? ""
        if role == "AXWebArea" { return el }
        if role == "AXToolbar" || role == "AXMenuBar" { return nil }
        var best: (AXUIElement, CGFloat)?
        for k in (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            if let w = findWebArea(k, depth: depth + 1, visited: &visited) {
                let a = AXTextSource.frame(of: w).map { $0.width * $0.height } ?? 0
                if best == nil || a > best!.1 { best = (w, a) }
            }
        }
        return best?.0
    }

    // MARK: Walk

    private struct Leaf { let el: AXUIElement; let raw: String; let frame: CGRect; let block: Int; let heading: Bool; let link: Bool; var code = false }
    private struct State { var leaves: [Leaf] = []; var nextBlock = 1; var skipLevel: Int?; var skipShort = false; var logged = 0; var chat = false }

    private static func dropLog(_ what: String, _ n: WNode, _ st: inout State) {
        guard st.logged < 40 else { return }
        st.logged += 1
        appLog("web-content: dropped (\(what)) \(n.label())")
    }

    private static func walk(_ n: WNode, block: Int, heading: Bool, link: Bool, inList: Bool, code: Bool, st: inout State) {
        if n.isStatic {
            if st.skipLevel == nil { st.leaves.append(Leaf(el: n.el, raw: n.text, frame: n.frame, block: block, heading: heading, link: link, code: code)) }
            return
        }
        var block = block, heading = heading, link = link, inList = inList, code = code
        if st.chat {   // a conversation: no junk-heading / link-list / promo filtering (a reply may well talk about newsletters or related work)
            if n.isLink { link = true }
            else if n.isHeading { block = newBlock(&st); heading = true }
            else if n.role == "AXList" { block = newBlock(&st); inList = true }
            else if AXWebScore.isBlock(n) { block = newBlock(&st) }
            if n.sub == "AXCodeStyleGroup" || n.desc == "code" { code = true }
            for k in n.kids where k.dead == nil { walk(k, block: block, heading: heading, link: link, inList: inList, code: code, st: &st) }
            return
        }
        if n.isLink { link = true }
        else if n.isHeading {
            let t = n.allTextLive.trimmingCharacters(in: .whitespacesAndNewlines)
            let lv = n.level == 0 ? 2 : n.level
            let kind = AXWebScore.junkHeadingKind(t)
            if kind > 0 { st.skipLevel = lv; st.skipShort = kind == 2; dropLog(kind == 1 ? "junk heading + rest of section" : "teaser heading", n, &st); return }
            if let sl = st.skipLevel { if lv <= sl { st.skipLevel = nil; st.skipShort = false } else { return } }
            block = newBlock(&st); heading = true
        } else if n.role == "AXList" {
            if n.linkDensity >= 0.6 { dropLog("link list", n, &st); return }   // navigation menu, "Related articles", reference list of links
            block = newBlock(&st); inList = true
        } else if AXWebScore.isBlock(n) {
            if !heading, !n.hasHeading, !n.inTitleBlock, n.liveText > 0, n.liveText <= 800, n.linkDensity >= 0.6, n.role == "AXGroup" || n.role == "AXArticle" { dropLog("link block", n, &st); return }
            block = newBlock(&st)
            if !heading, n.liveBlocks == 0 {
                let t = n.allTextLive.trimmingCharacters(in: .whitespacesAndNewlines)
                if st.skipShort {
                    if n.liveText >= 200, n.linkDensity < 0.5 { st.skipLevel = nil; st.skipShort = false } else { dropLog("teaser block", n, &st); return }
                }
                if st.skipLevel == nil, AXWebScore.isLabelPara(t) || (AXWebScore.isRelatedPara(t) && n.liveText < 240 && n.liveLink > 0)
                    || (n.liveText <= 220 && AXWebScore.isPromoPara(t)) { dropLog("ad/promo line", n, &st); return }
            }
        }
        for k in n.kids {
            if k.dead != nil { if st.skipLevel == nil { dropLog(k.dead!, k, &st) }; continue }
            walk(k, block: block, heading: heading, link: link, inList: inList, code: code, st: &st)
        }
    }

    private static func newBlock(_ st: inout State) -> Int { st.nextBlock += 1; return st.nextBlock }

    // MARK: Paragraphs

    /// Inline math (arXiv / MathML) comes out of Gecko as one tiny block per symbol ("r", "m", "u", "p" ...): spoken as one-letter sentences that no
    /// highlight can place. A leaf of at most 4 characters that sits on the same line, right next to the previous leaf, joins the previous leaf's
    /// paragraph; the text that resumes after it (the original block again) joins too.
    private static func mergeInline(_ ls: [Leaf]) -> [Leaf] {
        var out: [Leaf] = []
        var resume: (orig: Int, out: Int)?
        var merged = false
        for l in ls {
            guard let p = out.last else { out.append(l); continue }
            let po = ls[out.count - 1]   // the previous leaf as it was (original block id)
            let near = { (a: CGRect, b: CGRect) -> Bool in
                let ov = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                let gap = b.minX - a.maxX
                return ov >= 0.3 * min(a.height, b.height) && gap > -8 && gap < 40
            }
            let tiny = l.raw.trimmingCharacters(in: .whitespacesAndNewlines).count <= 4 && !l.link && !l.heading
            var adopt: Int?
            if l.block != po.block, l.heading == p.heading, near(p.frame, l.frame) {
                if tiny { adopt = p.block; if resume == nil || !merged { resume = (po.block, p.block) } }
                else if merged, let r = resume, l.block == r.orig { adopt = r.out }
            }
            if let b = adopt { out.append(Leaf(el: l.el, raw: l.raw, frame: l.frame, block: b, heading: l.heading, link: l.link, code: l.code)); merged = true }
            else { out.append(l); merged = false; resume = nil }
        }
        return out
    }

    /// Consecutive leaves of one block become one paragraph; citation markers are cut from the text but remembered as skip ranges.
    private static func assemble(_ st: State) -> [(AXChunk, heading: Bool)] {
        let chat = st.chat
        let leaves = mergeInline(st.leaves)
        var out: [(AXChunk, heading: Bool)] = []
        var i = 0
        while i < leaves.count {
            var j = i
            while j + 1 < leaves.count, leaves[j + 1].block == leaves[i].block { j += 1 }
            let group = Array(leaves[i...j]); i = j + 1
            var text = "", parts: [AXPart] = [], frame = CGRect.null, linkChars = 0, links = 0, prevLink = false
            for (gi, l) in group.enumerated() {
                let ns = l.raw as NSString
                var cites = l.code ? [] : citation.matches(in: l.raw, range: NSRange(location: 0, length: ns.length)).map(\.range)
                if gi == 0, l.heading, group.count > 1, let m = headingNumberOnly.firstMatch(in: l.raw, range: NSRange(location: 0, length: ns.length)) { cites.insert(m.range, at: 0) }
                else if gi == 0, l.heading, let m = headingNumber.firstMatch(in: l.raw, range: NSRange(location: 0, length: ns.length)) { cites.insert(m.range, at: 0) }
                if l.link, digitsOnly.firstMatch(in: l.raw, range: NSRange(location: 0, length: ns.length)) != nil {   // "12" / "3,4" footnote links
                    parts.append(AXPart(el: l.el, text: l.raw, offset: 0, frame: l.frame, skip: [NSRange(location: 0, length: ns.length)])); continue
                }
                var spoken = ""
                var pos = 0
                for c in cites { spoken += ns.substring(with: NSRange(location: pos, length: c.location - pos)); pos = c.location + c.length }
                spoken += ns.substring(from: pos)
                text += spoken
                if l.link { linkChars += spoken.count; if !prevLink { links += 1 } }
                prevLink = l.link
                if !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !cites.isEmpty {
                    parts.append(AXPart(el: l.el, text: l.raw, offset: 0, frame: l.frame, skip: cites))
                    frame = frame.union(l.frame)
                }
            }
            let t = text.replacingOccurrences(of: "\u{00A0}", with: " ").split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
            guard t.contains(where: { $0.isLetter || $0.isNumber }), !frame.isNull else { continue }
            if chat, AXChat.isNoise(t) { if st.logged < 40 { appLog("chat: dropped interface text \"\(t.prefix(50))\"") }; continue }
            let words = t.split(separator: " ").count
            let heading = group[0].heading
            if heading, headingNumberOnly.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil { continue }   // "1" of "1 Introduction" (own block in Gecko)
            // A lone link ("Download PDF", "Cite this article", "Next") is page furniture, not content.
            if !heading, links == 1, words <= 8, Double(linkChars) >= 0.9 * Double(t.count) { continue }
            out.append((AXChunk(text: t, frame: frame, parts: parts), heading))
        }
        return out
    }

    /// Flat AX trees hide wrapper divs, so sidebars show up only by position: when the long paragraphs sit in one column, blocks that lie
    /// entirely beside that column (right-hand sidebar, left-hand table of contents) are dropped.
    private static func dropSideColumns(_ paras: [(AXChunk, heading: Bool)]) -> [(AXChunk, heading: Bool)] {
        let long = paras.filter { !$0.heading && $0.0.text.count >= 120 }
        let total = long.reduce(0) { $0 + $1.0.text.count }
        guard total > 0 else { return paras }
        var weight: [Int: Int] = [:]
        for p in long { weight[Int((p.0.frame.minX / 40).rounded()), default: 0] += p.0.text.count }
        guard let (key, w) = weight.max(by: { $0.value < $1.value }), Double(w) >= 0.6 * Double(total) else { return paras }
        let col = long.filter { Int(($0.0.frame.minX / 40).rounded()) == key }.map(\.0.frame).reduce(CGRect.null) { $0.union($1) }
        var out: [(AXChunk, heading: Bool)] = []
        for p in paras {
            let f = p.0.frame
            if f.minX >= col.maxX - 4 || f.maxX <= col.minX + 4 {
                appLog("web-content: dropped (off-column x=\(Int(f.minX))..\(Int(f.maxX)), column \(Int(col.minX))..\(Int(col.maxX))) \"\(p.0.text.split(separator: " ").prefix(7).joined(separator: " "))\"")
                continue
            }
            out.append(p)
        }
        return out
    }

    private static func isStopHeading(_ p: (AXChunk, heading: Bool)) -> Bool {
        guard p.heading else { return false }
        var t = p.0.text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let f = t.first, f.isNumber || ".):- ".contains(f) || f == "§" { t.removeFirst() }
        return stopHeadings.contains(t.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Slicing (what to hand to the reader)

    /// Start paragraph for a fresh read: the first one whose top is inside the visible page.
    static func firstVisible(_ paras: [AXChunk], viewport v: CGRect) -> Int {
        // Text scrolled out of a Chromium scroller comes back with a zero-height frame at the scroller's edge: not visible.
        if let i = paras.firstIndex(where: { $0.frame.height >= 1 && $0.frame.minY >= v.minY - 1 && $0.frame.minY < v.maxY }) { return i }
        return paras.firstIndex(where: { $0.frame.height >= 1 && $0.frame.maxY > v.minY + 4 }) ?? max(0, paras.count - 1)
    }
}
