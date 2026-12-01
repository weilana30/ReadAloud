import AppKit
import ApplicationServices

/// Reader-mode style main-content selection for web pages (in the spirit of Mozilla Readability): the AX tree is copied into a light
/// node tree, every paragraph-like block votes for its ancestors (long text, commas, low link density), class / id hints and landmarks add
/// or subtract, the best container wins together with well-scoring siblings and the title block in front of it.
final class WNode {
    let el: AXUIElement
    let role: String, sub: String, desc: String
    let hint: String            // "class id" as the page wrote it
    let tokens: Set<String>     // lowercase words of the hint (camelCase and -_ split)
    var level = 0
    var text = ""               // AXStaticText only
    var frame = CGRect.zero
    var kids: [WNode] = []
    weak var parent: WNode?
    var order = 0
    var rawText = 0             // all text below, dead or not
    var liveText = 0, liveLink = 0, commas = 0, liveBlocks = 0
    var dead: String?           // reason this subtree is dropped
    var score = 0.0
    var isPara = false
    var isTitleBlock = false    // heading block in front of the container (title, authors): link-heavy lines in it are kept
    var inTitleBlock: Bool { isTitleBlock || (parent?.inTitleBlock ?? false) }

    init(el: AXUIElement, role: String, sub: String, desc: String, hint: String) {
        self.el = el; self.role = role; self.sub = sub; self.desc = desc; self.hint = hint
        self.tokens = WNode.tokenize(hint)
    }

    var isStatic: Bool { role == "AXStaticText" }
    var isLink: Bool { role == "AXLink" }
    var isHeading: Bool { role == "AXHeading" }
    var linkDensity: Double { liveText == 0 ? 0 : Double(liveLink) / Double(liveText) }
    var hasHeading: Bool { isHeading || kids.contains { !$0.isStatic && $0.dead == nil && $0.hasHeading } }
    var allText: String { isStatic ? text : kids.map(\.allText).joined(separator: " ") }
    var allTextLive: String { isStatic ? text : kids.filter { $0.dead == nil }.map(\.allTextLive).joined(separator: " ") }

    static func tokenize(_ s: String) -> Set<String> {
        var spaced = ""
        var prev: Character = " "
        for c in s {
            if c.isUppercase, prev.isLowercase { spaced.append(" ") }
            spaced.append(c); prev = c
        }
        return Set(spaced.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init))
    }

    /// First words of the text, for log lines.
    func label() -> String {
        let t = allText.split(whereSeparator: { $0.isWhitespace }).prefix(7).joined(separator: " ")
        let h = hint.trimmingCharacters(in: .whitespaces)
        return "\(role.replacingOccurrences(of: "AX", with: ""))\(h.isEmpty ? "" : " [\(h.prefix(50))]") \"\(t)\""
    }
}

enum AXWebScore {
    private static let limit = 25000
    private static let skipRoles: Set<String> = ["AXImage", "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTextField",
        "AXTextArea", "AXComboBox", "AXSlider", "AXProgressIndicator", "AXToolbar", "AXMenu", "AXMenuBar", "AXMenuItem", "AXListMarker", "AXScrollBar",
        "AXSearchField", "AXTabGroup", "AXDisclosureTriangle", "AXIncrementor", "AXLevelIndicator"]
    private static let skipSubroles: Set<String> = ["AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkContentInfo", "AXLandmarkComplementary",
        "AXLandmarkSearch", "AXApplicationDialog", "AXApplicationAlertDialog", "AXSearchField", "AXDocumentNote"]

    /// Hint words that mark a block as page furniture (dropped wherever they appear, unless the block is most of the page).
    private static let strongNegative: Set<String> = ["ad", "ads", "adv", "advert", "adverts", "advertisement", "advertisements", "advertising", "adslot", "sponsor",
        "sponsors", "sponsored", "sponsorship", "promo", "promos", "promoted", "promotion", "related", "recommend", "recommended", "recommendation",
        "recommendations", "share", "shares", "sharing", "social", "comment", "comments", "commentlist", "disqus", "footer", "nav", "navbar", "navigation",
        "menu", "sidebar", "aside", "newsletter", "subscribe", "subscription", "signup", "cookie", "cookies", "consent", "gdpr", "onetrust", "popup", "modal",
        "widget", "widgets", "outbrain", "taboola", "bio", "authorbio", "paywall", "breadcrumb", "breadcrumbs", "toolbar", "toc", "caption", "figcaption",
        "gallery", "slideshow", "carousel", "alert", "alerts", "notice", "notification", "announcement", "trending", "teaser", "teasers", "dismiss", "overlay"]
    private static let weakNegative: Set<String> = ["header", "banner", "meta", "masthead", "hero"]
    private static let positive: Set<String> = ["article", "content", "main", "post", "entry", "story", "body", "text", "paper", "abstract", "prose", "page"]

    /// Headings that open a section which runs to the end of the content (comments, signup boxes, share bars, author bio).
    private static let endingHeading = try! NSRegularExpression(pattern: "^\\s*(?:leave a (?:reply|comment)|(?:\\d+ )?comments?(?: \\(\\d+\\))?|responses?|subscribe\\b.*|sign up\\b.*|join (?:our|the)\\b.*|newsletter|(?:about|meet) the authors?|about me|advertisement|sponsored\\b.*|share(?: this\\b.*)?|follow us\\b.*|join the conversation|more from (?:the )?author)\\s*:?\\s*$", options: .caseInsensitive)
    /// Headings of link / teaser boxes: only the short blocks right after them are dropped.
    private static let relatedHeading = try! NSRegularExpression(pattern: "^\\s*(?:related(?: articles| posts| stories| reading| content| links| coverage)?|you (?:may|might) also (?:like|enjoy)|more (?:stories|articles|from\\b.*|on this topic)|recommended(?: for you| reading)?|trending(?: now)?|popular(?: posts| stories| articles)?|read next|latest (?:news|posts|stories)|top stories|most read|don.t miss)\\s*:?\\s*$", options: .caseInsensitive)
    private static let promoPara = try! NSRegularExpression(pattern: "\\b(?:advertisement|sponsored|sponsor|subscribe|sign up for|signup|newsletter|buy now|limited[- ]time offer|limited offer|click here|free trial|follow us|share this|all rights reserved|accept (?:all )?cookies|we use cookies|cookie (?:policy|settings|preferences)|privacy policy|terms of (?:use|service)|download our app|create an account|log ?in to)\\b|©", options: .caseInsensitive)
    private static let labelPara = try! NSRegularExpression(pattern: "^\\s*(?:advertisement|ad|sponsored(?: content)?|continue reading(?: below)?|story continues(?: below(?: advertisement)?)?|read more|related(?: articles| stories)?:?|scroll to continue(?: reading)?|skip advertisement|supported by)\\s*$", options: .caseInsensitive)
    private static let relatedPara = try! NSRegularExpression(pattern: "^\\s*(?:related|read (?:also|more|next)|also read|see also|more from|recommended)\\b\\s*[:\\-–—]", options: .caseInsensitive)

    /// 1 = section runs to the end, 2 = teaser box (short blocks only), 0 = ordinary heading.
    static func junkHeadingKind(_ t: String) -> Int {
        let r = NSRange(location: 0, length: (t as NSString).length)
        if endingHeading.firstMatch(in: t, range: r) != nil { return 1 }
        return relatedHeading.firstMatch(in: t, range: r) != nil ? 2 : 0
    }
    static func isPromoPara(_ t: String) -> Bool { promoPara.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil }
    static func isLabelPara(_ t: String) -> Bool { labelPara.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil }
    static func isRelatedPara(_ t: String) -> Bool { relatedPara.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil }

    // MARK: Build

    struct Tree { let root: WNode; var count = 0; var logged = 0 }

    static func build(web: AXUIElement) -> WNode? {
        var count = 0
        let r = make(web, parent: nil, depth: 0, count: &count)
        guard let root = r else { return nil }
        var order = 0
        func number(_ n: WNode) { n.order = order; order += 1; n.kids.forEach(number) }
        number(root)
        rawStats(root)
        let total = max(1, root.rawText)
        markDead(root, total: total)
        liveStats(root)
        return root
    }

    private static func make(_ el: AXUIElement, parent: WNode?, depth: Int, count: inout Int) -> WNode? {
        guard depth < 60, count < limit else { return nil }
        count += 1
        let role = AXTextSource.attr(el, kAXRoleAttribute) as? String ?? ""
        let sub = AXTextSource.attr(el, kAXSubroleAttribute) as? String ?? ""
        if depth > 0, skipRoles.contains(role) || skipSubroles.contains(sub) || sub == "AXSuperscriptStyleGroup" || sub == "AXSubscriptStyleGroup" { return nil }
        if let hidden = AXTextSource.attr(el, "AXHidden") as? Bool, hidden { return nil }
        var hint = ""
        for name in ["AXDOMClassList", "AXDOMIdentifier"] {
            let v = AXTextSource.attr(el, name)
            let s = (v as? String) ?? (v as? [String])?.joined(separator: " ") ?? ""
            if !s.isEmpty { hint += (hint.isEmpty ? "" : " ") + s }
        }
        let desc = (AXTextSource.attr(el, kAXRoleDescriptionAttribute) as? String)?.lowercased() ?? ""
        let n = WNode(el: el, role: role, sub: sub, desc: desc, hint: hint)
        n.parent = parent
        if role == "AXStaticText" {
            if sub == "AXSuperscript" || sub == "AXSubscript" { return nil }
            var t = AXTextSource.attr(el, kAXValueAttribute) as? String
            if (t ?? "").isEmpty { t = AXTextSource.attr(el, kAXTitleAttribute) as? String }
            guard let t, !t.isEmpty, let f = AXTextSource.frame(of: el) else { return nil }
            n.text = t; n.frame = f
            return n
        }
        if role == "AXHeading" { n.level = (AXTextSource.attr(el, "AXHeadingLevel") as? Int) ?? 0 }
        for k in (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            if let c = make(k, parent: n, depth: depth + 1, count: &count) { n.kids.append(c) }
        }
        return n
    }

    private static func rawStats(_ n: WNode) {
        if n.isStatic { n.rawText = n.text.count; return }
        n.kids.forEach(rawStats)
        n.rawText = n.kids.reduce(0) { $0 + $1.rawText }
    }

    private static func markDead(_ n: WNode, total: Int) {
        for k in n.kids {
            if !k.isStatic, k.dead == nil {
                if let w = k.tokens.first(where: { strongNegative.contains($0) }) {
                    // a wrapper like "page has-sidebar" holds the article itself: only drop blocks that are a minor part of the page
                    if Double(k.rawText) < 0.6 * Double(total) || k.rawText == 0 { k.dead = "hint '\(w)'" }
                } else if k.desc == "figure" || k.desc == "caption" {
                    k.dead = "figure"
                }
            }
            if k.dead == nil { markDead(k, total: total) }
        }
    }

    private static func liveStats(_ n: WNode) {
        if n.isStatic {
            n.liveText = n.text.count
            n.commas = n.text.reduce(0) { $0 + (($1 == "," || $1 == "，" || $1 == ";") ? 1 : 0) }
            return
        }
        var blocks = 0
        for k in n.kids where k.dead == nil {
            liveStats(k)
            n.liveText += k.liveText; n.liveLink += k.liveLink; n.commas += k.commas
            if !k.isStatic, !k.isLink, k.liveText > 0, isBlock(k) { blocks += 1 }
        }
        if n.isLink { n.liveLink = n.liveText }
        n.liveBlocks = blocks
    }

    static func isBlock(_ n: WNode) -> Bool {
        if n.isLink || n.isStatic { return false }
        if n.role == "AXGroup" { return !["text", "emphasis", "strong", "code", "mark", "insertion", "deletion", "subscript", "superscript", "abbreviation", "time", "inline", "span", "link"].contains(n.desc) }
        return true
    }

    // MARK: Score

    static func classWeight(_ n: WNode) -> Double {
        var w = 0.0
        if !n.tokens.isDisjoint(with: positive) { w += 25 }
        if !n.tokens.isDisjoint(with: weakNegative) { w -= 25 }
        if n.sub == "AXDocumentArticle" || n.desc == "article" { w += 20 }
        return w
    }

    /// Paragraph-like blocks vote for their ancestors: more and longer text, commas, little link text.
    private static func vote(_ n: WNode, ancestors: [WNode]) {
        if n.isStatic { return }
        if n.liveBlocks == 0, n.liveText >= 25, !n.isHeading, n.linkDensity < 0.5 {
            n.isPara = true
            let s = 1.0 + Double(n.commas) + min(Double(n.liveText) / 100, 3)
            for (i, a) in ancestors.reversed().prefix(6).enumerated() { a.score += i == 0 ? s : i == 1 ? s / 2 : s / Double(i * 3) }
        }
        let chain = ancestors + [n]
        for k in n.kids where k.dead == nil { vote(k, ancestors: chain) }
    }

    /// Chooses the nodes to read (document order): best container, well-scoring siblings, title blocks in front. Logs the decision.
    static func contentRoots(_ web: WNode) -> [WNode] {
        vote(web, ancestors: [])
        var pool = web
        var mains: [WNode] = []
        func findMain(_ n: WNode) {
            for k in n.kids where k.dead == nil && !k.isStatic {
                if k.sub == "AXLandmarkMain" || (k.role == "AXGroup" && k.desc == "main") { mains.append(k) } else { findMain(k) }
            }
        }
        findMain(web)
        if let m = mains.max(by: { $0.liveText < $1.liveText }), m.liveText >= 300 { pool = m }

        var best: WNode?, bestScore = 0.0
        func consider(_ n: WNode) {
            if !n.isStatic, !n.isPara {
                let s = n.score * (1 - n.linkDensity) + classWeight(n) - 0.1 * Double(n.rawText - n.liveText)
                if n.score > 0, s > bestScore { best = n; bestScore = s }
            }
            for k in n.kids where k.dead == nil && !k.isStatic { consider(k) }
        }
        consider(pool)
        guard let top = best, bestScore >= 15 else {
            appLog("web-content: no confident container (best score \(Int(bestScore))); reading \(pool === web ? "whole page" : "main landmark") \(pool.label())")
            return [pool]
        }
        var picked: [WNode] = [top]
        if let p = top.parent {
            let thr = max(10, 0.2 * top.score)
            for s in p.kids where s !== top && s.dead == nil && !s.isStatic {
                let ok = s.isPara ? (s.liveText > 80 && s.linkDensity < 0.25) : (s.score * (1 - s.linkDensity) >= thr && s.linkDensity < 0.35 && classWeight(s) >= 0)
                if ok { picked.append(s) }
            }
        }
        // Title / byline blocks in front of the container (an h1 or small block holding one), up to three levels up.
        var a: WNode? = top, depth = 0
        while let cur = a, let p = cur.parent, depth < 4 {
            for s in p.kids {
                if s === cur { break }
                if s.dead != nil || s.isStatic || picked.contains(where: { $0 === s }) { continue }
                if s.isHeading, s.level >= 1, s.level <= 2 { s.isTitleBlock = true; picked.append(s) }
                else if s.liveText < 3000, s.linkDensity < 0.85, containsH1(s) { s.isTitleBlock = true; picked.append(s) }
            }
            a = p; depth += 1
        }
        picked.sort { $0.order < $1.order }
        appLog("web-content: chose \(top.label()) score=\(Int(bestScore)) text=\(top.liveText) paras+\(picked.count - 1) extra blocks" + (pool === web ? "" : " within main landmark"))
        for s in picked where s !== top { appLog("web-content:   + \(s.label()) score=\(Int(s.score)) text=\(s.liveText)") }
        return picked
    }

    private static func containsH1(_ n: WNode) -> Bool {
        if n.dead != nil { return false }
        if n.isHeading, n.level <= 1 { return true }
        return n.kids.contains { !$0.isStatic && containsH1($0) }
    }
}
