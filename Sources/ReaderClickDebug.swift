import AppKit
import ApplicationServices

// Debug: click a known word at its live position.
extension Reader {
    /// `--debug-clickword "0.3@5,0.8@12"`: at each time, pick the word at that fraction of the words currently visible on screen (live boxes),
    /// log which word/sentence it is, and post a synthetic click (⌥-click unless click-to-jump mode is on) at its live centre.
    static func debugClickWord(frac: Double) {
        if let t = Reader.shared.target, Reader.topWindowID(at: CGPoint(x: t.frame.midX, y: t.frame.midY)) != t.windowID {   // test aid: raise the target (other windows may have come on top)
            NSRunningApplication(processIdentifier: t.pid)?.activate(options: [.activateIgnoringOtherApps])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { debugClickWordNow(frac: frac) }
            return
        }
        debugClickWordNow(frac: frac)
    }

    /// `--debug-wheel "-400@5,300@9"`: pixel scroll-wheel events (negative = scroll down) over the target window's centre.
    static func debugWheel(_ px: Int32) {
        guard let t = Reader.shared.target, let cur = Reader.currentWindow(t) else { return }
        let c = CGPoint(x: cur.frame.midX, y: cur.frame.midY)
        CGWarpMouseCursorPosition(c)
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: px, wheel2: 0, wheel3: 0)
        e?.location = c; e?.post(tap: .cghidEventTap)
        appLog("debug-wheel: \(px) px over \(Int(c.x)),\(Int(c.y))")
    }

    static func debugClickWordNow(frac: Double) {
        let r = Reader.shared
        guard let t = r.target, let cur = Reader.currentWindow(t) else { appLog("debug-clickword: no target"); return }
        var cands: [(rect: CGRect, word: String, sentence: Int, wi: Int)] = []
        let chunks = Array(Set(r.meta.map(\.chunk))).sorted()
        for ch in chunks {
            let idxs = r.meta.indices.filter { r.meta[$0].chunk == ch }
            guard let f = idxs.first else { continue }
            let m = r.meta[f], sh = Reader.liveShift(m.anchor)
            let vp = sh.viewport ?? cur.frame
            for (wi, w) in m.words.enumerated() {
                var rect: CGRect?
                if let b = w.rect { rect = b.offsetBy(dx: sh.dx, dy: sh.dy) }
                else if let e = w.ax, let fr = AXTextSource.frame(of: e), fr.intersects(vp) { rect = WordMapper.axRect(w, live: fr) }
                guard let rc = rect, vp.insetBy(dx: 4, dy: 4).contains(CGPoint(x: rc.midX, y: rc.midY)), cur.frame.contains(CGPoint(x: rc.midX, y: rc.midY)),
                      w.norm.count >= 4, let k = r.sentenceIndex(ofWord: wi, in: idxs) else { continue }
                cands.append((rc, w.norm, k, wi))
            }
        }
        guard !cands.isEmpty else { appLog("debug-clickword: no visible words"); return }
        let c = cands[min(cands.count - 1, Int(frac * Double(cands.count)))]
        let p = CGPoint(x: c.rect.midX, y: c.rect.midY)
        var info = "", safe = ProcessInfo.processInfo.environment["RA_STATIC_ONLY"] == nil
        let app = AXUIElementCreateApplication(t.pid); var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, let h = hit {
            let role = AXTextSource.attr(h, kAXRoleAttribute) as? String ?? "?"
            let v = (AXTextSource.attr(h, kAXValueAttribute) as? String).map { String($0.prefix(30)) } ?? ""
            info = " axHit=\(role) '\(v)'"
            if ProcessInfo.processInfo.environment["RA_STATIC_ONLY"] != nil {   // chat apps: only click plain message text (no link/button/input on the way up)
                var chain = [role]; var e = h
                for _ in 0..<6 { guard let up = AXTextSource.attr(e, kAXParentAttribute) else { break }; e = up as! AXUIElement; chain.append(AXTextSource.attr(e, kAXRoleAttribute) as? String ?? "?") }
                safe = role == "AXStaticText" && !chain.contains { ["AXLink", "AXButton", "AXTextField", "AXTextArea", "AXMenuItem", "AXPopUpButton", "AXCheckBox"].contains($0) }
                info = " axChain=\(chain.prefix(4).joined(separator: ">")) safe=\(safe)"
            } else if role != "AXStaticText" { safe = true }
        }
        guard safe else { appLog("debug-clickword: skipped (not plain message text)\(info)"); return }
        appLog("debug-clickword: frac \(frac) EXPECT word '\(c.word)' (#\(c.wi)) sentence \(c.sentence) '\(r.meta[c.sentence].text.prefix(48))' at \(Int(p.x)),\(Int(p.y)); window \(cur.frame) of \(cands.count) visible words\(info)")
        for ty in [CGEventType.leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: nil, mouseType: ty, mouseCursorPosition: p, mouseButton: .left)
            if !ClickJump.shared.mode { e?.flags = .maskAlternate }
            e?.post(tap: .cghidEventTap)
        }
    }
}
