import AppKit
import ApplicationServices

/// Debug: `--debug-ff-scroll "<exact window title>|wheel-60@2,wheelline-3@4,tovis@6,key@8"` (RA_PID selects the process). Posts one scroll to the page of that
/// Firefox window per step and logs the movement of the first heading (an anchor in the page) before/after, so scroll methods can be measured.
enum FirefoxDebug {
    static var nearEl: AXUIElement?
    static func run(spec: String) {
        let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let steps = parts[1].split(separator: ",").map(String.init)
        for s in steps {
            let a = s.split(separator: "@"); guard a.count == 2, let at = Double(a[1]) else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { DispatchQueue.global().async { one(title: parts[0], step: String(a[0])) } }
        }
    }

    private static func one(title: String, step: String) {
        let want = pid_t(ProcessInfo.processInfo.environment["RA_PID"] ?? "")
        guard let app = NSWorkspace.shared.runningApplications.first(where: { (want != nil ? $0.processIdentifier == want : $0.bundleIdentifier == "org.mozilla.firefox") }),
              let t = Reader.windowForApp(pid: app.processIdentifier, name: "Firefox", bundle: app.bundleIdentifier, titleContains: title, anySpace: true) else { appLog("ff-debug: no window"); return }
        AXTextSource.strictWindow = true; AXTextSource.strictTitle = title
        guard let page = AXTextSource.webPage(pid: t.pid, windowTitle: t.title, windowFrame: t.frame), let first = page.paras.first else { appLog("ff-debug: no page"); return }
        let y0 = first.frame.minY
        let vp = page.viewport
        let at = CGPoint(x: vp.midX, y: vp.midY)
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        if step.hasPrefix("wheel-") || step.hasPrefix("wheel") && !step.hasPrefix("wheelline") {
            Reader.postScroll(Int32(step.dropFirst(5)) ?? 0, at: at, pid: t.pid, windowID: t.windowID)
        } else if step.hasPrefix("wheelline") {
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(step.dropFirst(9)) ?? 0, wheel2: 0, wheel3: 0)
            e?.location = at; e?.postToPid(t.pid)
        } else if step == "key" { Reader.postKey(121, pid: t.pid) }
        else if step.hasPrefix("tovis") {
            let n = Int(step.dropFirst(5)) ?? 10
            if n < page.paras.count, let el = page.paras[n].parts.first?.el {
                appLog("ff-debug: AXScrollToVisible on para \(n) (y \(Int(page.paras[n].frame.minY))) -> \(AXUIElementPerformAction(el, "AXScrollToVisible" as CFString).rawValue)")
            }
        } else if step == "actions" {
            let sa = AXTextSource.attr(page.web, kAXParentAttribute) as! AXUIElement
            for (n, e) in [("web", page.web), ("scrollarea", sa)] {
                var acts: CFArray?; AXUIElementCopyActionNames(e, &acts)
                var attrs: CFArray?; AXUIElementCopyAttributeNames(e, &attrs)
                appLog("ff-debug \(n): actions=\((acts as? [String]) ?? []) attrs=\((attrs as? [String]) ?? [])")
            }
            if let el = page.paras.first?.parts.first?.el { var acts: CFArray?; AXUIElementCopyActionNames(el, &acts); appLog("ff-debug text: actions=\((acts as? [String]) ?? [])") }
        } else if step.hasPrefix("kc") {   // kc<keycode>x<count>: that key, count times, 16 ms apart
            let q = step.dropFirst(2).split(separator: "x")
            for _ in 0..<(Int(q.last ?? "1") ?? 1) { Reader.postKey(CGKeyCode(Int(q[0]) ?? 125), pid: t.pid); Thread.sleep(forTimeInterval: 0.016) }
        } else if step == "bounds" {   // element frame vs kAXBoundsForRange of its first word, for the paragraphs around the viewport
            for p in page.paras where p.frame.maxY > vp.minY - 300 && p.frame.minY < vp.maxY + 300 {
                guard let part = p.parts.first, let el = part.el else { continue }
                var r = CFRange(location: part.offset, length: min(5, (part.text as NSString).length)); let rv = AXValueCreate(.cfRange, &r)!
                var out: CFTypeRef?; let err = AXUIElementCopyParameterizedAttributeValue(el, "AXBoundsForRange" as CFString, rv, &out)
                var rect = CGRect.zero; if err == .success, let o = out { AXValueGetValue(o as! AXValue, .cgRect, &rect) }
                appLog("ff-debug bounds: frame y=\(Int(part.frame.minY)) h=\(Int(part.frame.height)) x=\(Int(part.frame.minX)) | first word range \(r.location),\(r.length) -> err \(err.rawValue) rect y=\(Int(rect.minY)) x=\(Int(rect.minX)) h=\(Int(rect.height)) | '\(part.text.prefix(24))'")
            }
        } else if step == "cmp" {   // anchor (first paragraph) y vs a paragraph near the viewport top (kept from the first "cmp"), each read live
            if nearEl == nil { nearEl = page.paras.first(where: { $0.frame.minY > vp.minY + 50 && $0.parts.first?.el != nil })?.parts.first?.el }
            let ay = AXFirefox.anchorY().map { Int($0) } ?? -1, ny = nearEl.flatMap { AXTextSource.frame(of: $0) }.map { Int($0.minY) } ?? -1
            appLog("ff-debug cmp: anchor y=\(ay) near y=\(ny) sum=\(ay - ny)")
        } else if step == "pagedown" {
            let sa = AXTextSource.attr(page.web, kAXParentAttribute) as! AXUIElement
            appLog("ff-debug: AXScrollDownByPage -> \(AXUIElementPerformAction(sa, "AXScrollDownByPage" as CFString).rawValue)")
        }
        Thread.sleep(forTimeInterval: 0.8)
        let again = AXTextSource.webPage(pid: t.pid, windowTitle: t.title, windowFrame: t.frame)
        appLog("ff-debug \(step): frontmost=\(front) first para y \(Int(y0)) -> \(Int(again?.paras.first?.frame.minY ?? -99999)) viewport=\(vp)")
    }
}
