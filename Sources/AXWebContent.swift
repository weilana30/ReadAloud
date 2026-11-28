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
    }

    private static let skipRoles: Set<String> = ["AXImage", "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTextField",
        "AXTextArea", "AXComboBox", "AXSlider", "AXProgressIndicator", "AXToolbar", "AXMenu", "AXMenuBar", "AXMenuItem", "AXListMarker", "AXScrollBar",
        "AXSearchField", "AXTabGroup", "AXDisclosureTriangle", "AXIncrementor", "AXLevelIndicator"]
    private static let skipSubroles: Set<String> = ["AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkContentInfo", "AXLandmarkComplementary",
        "AXLandmarkSearch", "AXApplicationDialog", "AXApplicationAlertDialog", "AXSearchField", "AXDocumentNote"]
    private static let inlineDescriptions: Set<String> = ["text", "emphasis", "strong", "code", "mark", "insertion", "deletion", "subscript", "superscript",
        "abbreviation", "time", "inline", "span", "link"]
    private static let junkNames = try! NSRegularExpression(pattern: "cookie|consent|gdpr|onetrust|newsletter|advert|breadcrumb|toolbar|paywall", options: .caseInsensitive)
    private static let citation = try! NSRegularExpression(pattern: "\\s*\\[\\s*\\d+(?:\\s*[–—\\-,]\\s*\\d+)*\\s*\\]")
    /// Section numbers in front of a heading ("2.1 Methods", "3. Results", "IV. Discussion"): the splitter would speak them as a sentence of their own.
    private static let headingNumber = try! NSRegularExpression(pattern: "^\\s*(?:\\d+(?:\\.\\d+)*[.)]?|[IVX]+\\.)\\s+(?=\\p{L})")
    private static let digitsOnly = try! NSRegularExpression(pattern: "^[\\s\\d,.;–—\\-*†‡§]+$")
    private static let limit = 25000

    // MARK: Entry points

    /// The page shown in the window, or nil when the window has no web area (not a browser, or the browser's AX tree is not available).
    static func page(window: AXUIElement) -> Page? {
        var visited = 0
        guard let web = findWebArea(window, depth: 0, visited: &visited), let wf = AXTextSource.frame(of: web) else { return nil }
        let vp = viewport(web: web) ?? wf
        var root = web
        visited = 0
        if let m = findContentRoot(web, depth: 0, visited: &visited) { root = m }
        var st = State()
        walk(root, depth: 0, block: 0, heading: false, link: false, inList: false, st: &st)
        var paras = assemble(st)
        var stopped = false
        if stopAtReferences, let i = paras.firstIndex(where: { isStopHeading($0) }) {
            appLog("web: stopping at heading '\(paras[i].0.text)' (\(paras.count - i) paragraphs after it skipped)")
            paras = Array(paras[..<i]); stopped = true
        }
        return Page(paras: paras.map(\.0), web: web, viewport: vp, stoppedAtReferences: stopped)
    }

    /// Scroll position probe: the page's top edge in screen coordinates (decreases as the page scrolls down).
    static func webY(_ web: AXUIElement) -> CGFloat? { AXTextSource.frame(of: web)?.minY }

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

    /// Chromium only builds its accessibility tree for page content when asked; harmless for other apps.
    static func enableChromiumAccessibility(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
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

    /// The page's main landmark, else its largest article; nil if the page has neither.
    private static func findContentRoot(_ web: AXUIElement, depth: Int, visited: inout Int) -> AXUIElement? {
        var main: AXUIElement?, articles: [AXUIElement] = []
        func scan(_ el: AXUIElement, _ d: Int) {
            guard d < 40, visited < limit, main == nil else { return }
            visited += 1
            let sub = AXTextSource.attr(el, kAXSubroleAttribute) as? String ?? ""
            let role = AXTextSource.attr(el, kAXRoleAttribute) as? String ?? ""
            if sub == "AXLandmarkMain" || (role == "AXGroup" && (AXTextSource.attr(el, kAXRoleDescriptionAttribute) as? String)?.lowercased() == "main") { main = el; return }
            if sub == "AXDocumentArticle" { articles.append(el); return }
            if skipRoles.contains(role) || role == "AXStaticText" { return }
            if sub == "AXLandmarkNavigation" || sub == "AXLandmarkBanner" || sub == "AXLandmarkContentInfo" { return }
            for k in (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { scan(k, d + 1) }
        }
        scan(web, 0)
        if let main { return main }
        return articles.max { (AXTextSource.frame(of: $0)?.height ?? 0) < (AXTextSource.frame(of: $1)?.height ?? 0) }
    }

    // MARK: Walk

    private struct Leaf { let el: AXUIElement; let raw: String; let frame: CGRect; let block: Int; let heading: Bool; let link: Bool }
    private struct State { var leaves: [Leaf] = []; var nextBlock = 1; var visited = 0 }

    private static func walk(_ el: AXUIElement, depth: Int, block: Int, heading: Bool, link: Bool, inList: Bool, st: inout State) {
        guard depth < 60, st.visited < limit else { return }
        st.visited += 1
        let role = AXTextSource.attr(el, kAXRoleAttribute) as? String ?? ""
        let sub = AXTextSource.attr(el, kAXSubroleAttribute) as? String ?? ""
        if skipRoles.contains(role) || skipSubroles.contains(sub) { return }
        if let hidden = AXTextSource.attr(el, "AXHidden") as? Bool, hidden { return }
        for name in ["AXDOMIdentifier", "AXDOMClassList"] {
            let v = AXTextSource.attr(el, name)
            let s = (v as? String) ?? (v as? [String])?.joined(separator: " ") ?? ""
            if !s.isEmpty, junkNames.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil { return }
        }
        if role == "AXStaticText" {
            if sub == "AXSuperscript" || sub == "AXSubscript" { return }
            var text = AXTextSource.attr(el, kAXValueAttribute) as? String
            if (text ?? "").isEmpty { text = AXTextSource.attr(el, kAXTitleAttribute) as? String }
            if let text, !text.isEmpty, let f = AXTextSource.frame(of: el) {
                st.leaves.append(Leaf(el: el, raw: text, frame: f, block: block, heading: heading, link: link))
            }
            return
        }
        var block = block, heading = heading, link = link, inList = inList
        if role == "AXLink" { link = true }
        else if role == "AXHeading" { block = newBlock(&st); heading = true }
        else if role == "AXList" {
            if linkDensity(el) >= 0.6 { return }   // navigation menu, "Related articles", reference list of links
            block = newBlock(&st); inList = true
        } else if isBlock(el, role: role) { block = newBlock(&st) }
        else if role == "AXListMarker" { return }
        for k in (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            walk(k, depth: depth + 1, block: block, heading: heading, link: link, inList: inList, st: &st)
        }
    }

    private static func newBlock(_ st: inout State) -> Int { st.nextBlock += 1; return st.nextBlock }

    private static func isBlock(_ el: AXUIElement, role: String) -> Bool {
        if role == "AXLink" || role == "AXStaticText" { return false }
        if role == "AXGroup" {
            let d = (AXTextSource.attr(el, kAXRoleDescriptionAttribute) as? String)?.lowercased() ?? "group"
            return !inlineDescriptions.contains(d)
        }
        return true
    }

    /// Fraction of the text under `el` that sits inside links (cheap bounded walk).
    private static func linkDensity(_ el: AXUIElement) -> Double {
        var total = 0, links = 0, n = 0
        func go(_ e: AXUIElement, _ inLink: Bool, _ d: Int) {
            guard d < 12, n < 400 else { return }
            n += 1
            let role = AXTextSource.attr(e, kAXRoleAttribute) as? String ?? ""
            if role == "AXStaticText" {
                let c = (AXTextSource.attr(e, kAXValueAttribute) as? String ?? "").count
                total += c; if inLink { links += c }
                return
            }
            for k in (AXTextSource.attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { go(k, inLink || role == "AXLink", d + 1) }
        }
        go(el, false, 0)
        return total == 0 ? 0 : Double(links) / Double(total)
    }

    // MARK: Paragraphs

    /// Consecutive leaves of one block become one paragraph; citation markers are cut from the text but remembered as skip ranges.
    private static func assemble(_ st: State) -> [(AXChunk, heading: Bool)] {
        var out: [(AXChunk, heading: Bool)] = []
        var i = 0
        while i < st.leaves.count {
            var j = i
            while j + 1 < st.leaves.count, st.leaves[j + 1].block == st.leaves[i].block { j += 1 }
            let group = Array(st.leaves[i...j]); i = j + 1
            var text = "", parts: [AXPart] = [], frame = CGRect.null, linkChars = 0, links = 0, prevLink = false
            for (gi, l) in group.enumerated() {
                let ns = l.raw as NSString
                var cites = citation.matches(in: l.raw, range: NSRange(location: 0, length: ns.length)).map(\.range)
                if gi == 0, l.heading, let m = headingNumber.firstMatch(in: l.raw, range: NSRange(location: 0, length: ns.length)) { cites.insert(m.range, at: 0) }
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
            let words = t.split(separator: " ").count
            let heading = group[0].heading
            // A lone link ("Download PDF", "Cite this article", "Next") is page furniture, not content.
            if !heading, links == 1, words <= 8, Double(linkChars) >= 0.9 * Double(t.count) { continue }
            out.append((AXChunk(text: t, frame: frame, parts: parts), heading))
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
        if let i = paras.firstIndex(where: { $0.frame.minY >= v.minY - 1 && $0.frame.minY < v.maxY }) { return i }
        return paras.firstIndex(where: { $0.frame.maxY > v.minY + 4 }) ?? max(0, paras.count - 1)
    }
}
