import AppKit
import ApplicationServices

/// Conversation apps and sites (Claude, ChatGPT, ... as Electron apps or in a browser): the content to read is the transcript, in order, user
/// turns and assistant turns alike (code blocks as text, lists, headings). Everything around it is left out: sidebar (conversation list), top bar,
/// model picker, the message composer, buttons (copy / retry / thumbs), "Thinking" / tool-use chips, timestamps, "You said" labels, the disclaimer
/// footer. Role-based skipping (buttons, text fields, landmarks) happens when the tree is built (AXWebScore); this file adds the chat-specific
/// part: which container is the transcript, which short lines are interface text, and the transcript's visible rectangle.
enum AXChat {
    private static let sites = ["claude.ai", "chatgpt.com", "chat.openai.com", "gemini.google.com", "copilot.microsoft.com", "chat.mistral.ai", "grok.com"]

    /// True for a chat app (by bundle id) or a chat site open in a browser (by the web area's URL host).
    static func isChat(web: AXUIElement) -> Bool {
        var pid: pid_t = 0
        AXUIElementGetPid(web, &pid)
        if AXAccess.isChatApp(pid: pid) { return true }
        guard let u = AXTextSource.attr(web, "AXURL") else { return false }
        let host = ((u as? URL) ?? (u as? String).flatMap { URL(string: $0) })?.host?.lowercased() ?? ""
        return sites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// A page that is a conversation whatever its address: an ARIA log / feed holds most of the text.
    static func hasTranscript(_ web: WNode) -> Bool {
        var best = 0
        func scan(_ n: WNode) {
            for k in n.kids where k.dead == nil && !k.isStatic {
                if k.sub == "AXApplicationLog" || k.desc == "log" || k.desc == "feed" { best = max(best, k.liveText) } else { scan(k) }
            }
        }
        scan(web)
        return best >= 200 && Double(best) >= 0.5 * Double(max(1, web.liveText))
    }

    /// Measured in Chrome: one posted arrow-down press scrolls a transcript by 40 pt.
    static let pointsPerKey: CGFloat = 40

    // MARK: Interface text

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: .caseInsensitive) }
    private static let noise: [NSRegularExpression] = [
        // thinking / tool-use chips
        re("^\\s*(?:thinking|reasoning|searching|researching|analy[sz]ing|working|running|generating|browsing|loading|writing)(?:\\s+(?:the web|deeply|hard|it through))?\\s*(?:…|\\.\\.\\.)\\s*$"),
        re("^\\s*(?:thought|reasoned|worked|researched|thinking|reasoning)\\s+for\\s+[\\w .]{1,30}$"),
        re("^\\s*(?:searched|used|ran|read|analy[sz]ed|browsed|fetched)\\s+(?:the web|web|\\d+\\s+(?:tools?|sources?|steps?|results?|websites?|pages?)|a tool|code|files?)\\s*$"),
        // clock times, dates, relative times
        re("^\\s*\\d{1,2}:\\d{2}(?::\\d{2})?\\s*(?:am|pm)?\\s*$"),
        re("^\\s*(?:today|yesterday|just now|now)\\s*$"),
        re("^\\s*\\d+\\s*(?:s|sec|secs|seconds?|m|min|mins|minutes?|h|hrs?|hours?|d|days?|w|weeks?)\\s+ago\\s*$"),
        re("^\\s*(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*,?\\s+\\w+\\s+\\d{1,2}(?:,?\\s+\\d{4})?\\s*$"),
        // turn labels, version pagers
        re("^\\s*(?:you|user|me|claude|chatgpt|assistant|gemini|copilot)(?:\\s+said)?\\s*:?\\s*$"),
        re("^\\s*[\\w.-]+(?:\\s[\\w.-]+)?\\s+said\\s*:?\\s*$"),
        re("^\\s*\\d+\\s*/\\s*\\d+\\s*$"),
        // buttons rendered as text, and other controls
        re("^\\s*(?:copy|copied|retry|try again|edit|regenerate|share|like|dislike|good response|bad response|read aloud|more actions|show more|show less|scroll to bottom|jump to latest|new chat|stop|stop response|stop generating|save|download|open in canvas|run|preview|collapse|expand)\\s*$"),
        // disclaimer footer
        re("\\b(?:can make mistakes|double-check (?:its |responses|important)|check important info|may display inaccurate info|is ai and can make)\\b"),
    ]

    /// A short line of interface text, not part of the conversation.
    static func isNoise(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count < 160 else { return false }
        let r = NSRange(location: 0, length: (s as NSString).length)
        return noise.contains { $0.firstMatch(in: s, range: r) != nil }
    }

    // MARK: Transcript container

    /// The nodes to read: a log / feed container (ARIA role log or feed) that holds most of the text, else the main landmark, else the whole page.
    /// Sidebars and bars that are not marked up are removed later by position (AXWebContent.dropSideColumns).
    static func roots(_ web: WNode) -> [WNode] {
        var logs: [WNode] = []
        var mains: [WNode] = []
        func scan(_ n: WNode) {
            for k in n.kids where k.dead == nil && !k.isStatic {
                if k.sub == "AXApplicationLog" || k.desc == "log" || k.desc == "feed" { logs.append(k) }
                else if k.sub == "AXLandmarkMain" || (k.role == "AXGroup" && k.desc == "main") { mains.append(k); scan(k) }
                else { scan(k) }
            }
        }
        scan(web)
        let total = max(1, web.liveText)
        if let l = logs.max(by: { $0.liveText < $1.liveText }), l.liveText >= 80, Double(l.liveText) >= 0.3 * Double(total) {
            appLog("chat: transcript = \(l.label()) text=\(l.liveText) of \(total)")
            return [l]
        }
        if let m = mains.max(by: { $0.liveText < $1.liveText }), m.liveText >= 80 {
            appLog("chat: transcript = main landmark text=\(m.liveText) of \(total)")
            return [m]
        }
        appLog("chat: transcript = whole page text=\(total)")
        return [web]
    }

    /// The scroller's visible rectangle: the first container below the roots that holds more than one child (the message list). Chromium clips
    /// the frames of everything inside a scroller to its visible area, so this frame is the visible part of the transcript. Also returns the element.
    static func viewport(roots: [WNode], web: AXUIElement) -> (rect: CGRect, el: AXUIElement)? {
        guard var n = roots.first else { return nil }
        while true {
            let live = n.kids.filter { $0.dead == nil && !$0.isStatic }
            if live.count == 1, n.kids.filter({ $0.isStatic }).isEmpty { n = live[0] } else { break }
        }
        guard let f = AXTextSource.frame(of: n.el), f.height > 80, f.width > 120 else { return nil }
        if let wf = AXTextSource.frame(of: web), f.height >= wf.height - 1, f.width >= wf.width - 1 { return nil }   // not a scroller: the page itself
        return (f, n.el)
    }
}
