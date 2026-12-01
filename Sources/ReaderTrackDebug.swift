import AppKit
import ApplicationServices

/// Debug: `--debug-track "App|window title part|op@seconds;op@seconds"` plays user actions on a TEST window through Accessibility:
/// `scroll=+0.05` (adds to the page's vertical scroll-bar value), `scrollburst=0.01x20` (20 small scroll steps, 16 ms apart), `move=40,30`
/// (moves the window by that many points), `moveto=x,y`, `resize=dw,dh`. Logs what was done with the `track:` prefix.
enum TrackDebug {
    static func run(spec: String) {
        let p = spec.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3 else { trackLog("debug: bad spec"); return }
        for step in p[2].split(separator: ";") {
            let a = step.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { do1(app: p[0], title: p[1], op: String(a[0])) }
        }
    }

    private static func do1(app name: String, title: String, op: String) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) else { return }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        // Windows on another Space are missing from AXWindows: fall back to the app's focused window (test hosts are always focused).
        let wins = ((AXTextSource.attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []) + [AXTextSource.attr(ax, kAXFocusedWindowAttribute)].compactMap { $0.map { $0 as! AXUIElement } }
        guard let win = wins.first(where: { (AXTextSource.attr($0, kAXTitleAttribute) as? String ?? "").contains(title) }) else {
            trackLog("debug: no \(name) window with '\(title)'"); return
        }
        let kv = op.split(separator: "=", maxSplits: 1).map(String.init)
        let val = kv.count > 1 ? kv[1] : ""
        switch kv[0] {
        case "scroll", "scrollburst":
            guard let bar = verticalBar(win) else { trackLog("debug: no vertical scroll bar"); return }
            var n = 1; var d = Double(val) ?? 0
            if kv[0] == "scrollburst" { let q = val.split(separator: "x"); d = Double(q[0]) ?? 0; n = Int(q.count > 1 ? q[1] : "10") ?? 10 }
            for i in 0..<n {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.016) {
                    guard let v = AXTextSource.attr(bar, kAXValueAttribute) as? Double else { return }
                    if i == 0 { trackLog("debug: user scroll starts (scroll bar \(String(format: "%.4f", v)), \(n) steps of \(d))") }
                    AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: min(1, max(0, v + d))))
                }
            }
        case "move", "moveto":
            let q = val.split(separator: ",").compactMap { Double($0) }
            guard q.count == 2, let f = AXTextSource.frame(of: win) else { return }
            var to = kv[0] == "move" ? CGPoint(x: f.minX + q[0], y: f.minY + q[1]) : CGPoint(x: q[0], y: q[1])
            trackLog("debug: moving the window from \(Int(f.minX)),\(Int(f.minY)) to \(Int(to.x)),\(Int(to.y))")
            if let v = AXValueCreate(.cgPoint, &to) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v) }
        case "resize":
            let q = val.split(separator: ",").compactMap { Double($0) }
            guard q.count == 2, let f = AXTextSource.frame(of: win) else { return }
            var s = CGSize(width: f.width + q[0], height: f.height + q[1])
            trackLog("debug: resizing the window to \(Int(s.width))x\(Int(s.height))")
            if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v) }
        default: break
        }
    }

    private static func verticalBar(_ el: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth < 10 else { return nil }
        let role = AXTextSource.attr(el, kAXRoleAttribute) as? String
        let kids = (AXTextSource.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        if role == "AXScrollArea" {
            for k in kids where AXTextSource.attr(k, kAXRoleAttribute) as? String == "AXScrollBar" && (AXTextSource.attr(k, kAXOrientationAttribute) as? String) == "AXVerticalOrientation" { return k }
        }
        for k in kids { if let b = verticalBar(k, depth: depth + 1) { return b } }
        return nil
    }
}
