import AppKit
import ApplicationServices

/// Debug: `--dump-tree "Safari:title part"` prints the window's AX tree (role/subrole/description/title/value/DOM id+class/frame).
enum AXDump {
    static func run(spec: String, out: String?) {
        var buf = ""
        func print(_ s: String) { buf += s + "\n" }
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == parts[0] && ($0.processIdentifier == pid_t(ProcessInfo.processInfo.environment["RA_PID"] ?? "") || ProcessInfo.processInfo.environment["RA_PID"] == nil) }) else { print("app not running"); exit(1) }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        func attr(_ e: AXUIElement, _ n: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
        func fr(_ e: AXUIElement) -> String {
            guard let p = attr(e, "AXPosition"), let s = attr(e, "AXSize") else { return "" }
            var pt = CGPoint.zero, sz = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &pt); AXValueGetValue(s as! AXValue, .cgSize, &sz)
            return "[\(Int(pt.x)),\(Int(pt.y)) \(Int(sz.width))x\(Int(sz.height))]"
        }
        var n = 0
        func dump(_ e: AXUIElement, _ d: Int) {
            guard d < 40, n < 4000 else { return }
            n += 1
            var val = (attr(e, "AXValue") as? String) ?? ""
            if val.count > 200 {
                let full = val
                var pn: CFArray?; AXUIElementCopyParameterizedAttributeNames(e, &pn)
                var an: CFArray?; AXUIElementCopyAttributeNames(e, &an)
                print("LONGVALUE len=\(full.count) words=\(full.split(separator: " ").count) nchars=\(attr(e, "AXNumberOfCharacters").map { "\($0)" } ?? "nil") visRange=\(attr(e, "AXVisibleCharacterRange").map { "\($0)" } ?? "nil")")
                print("  attrs=\((an as? [String]) ?? [])")
                print("  params=\((pn as? [String]) ?? [])")
                print("  head='\(full.prefix(40))' tail='\(full.suffix(40))'")
                for (loc, len) in [(0, 5), (max(0, full.utf16.count - 6), 5)] {
                    var r = CFRange(location: loc, length: len); let rv = AXValueCreate(.cfRange, &r)!
                    var out: CFTypeRef?
                    let err = AXUIElementCopyParameterizedAttributeValue(e, "AXBoundsForRange" as CFString, rv, &out)
                    var rect = CGRect.zero; if err == .success, let o = out { AXValueGetValue(o as! AXValue, .cgRect, &rect) }
                    print("  boundsForRange(\(loc),\(len)) err=\(err.rawValue) rect=\(rect)")
                }
            }
            if ProcessInfo.processInfo.environment["RA_DUMP_ATTRS"] != nil, ["AXWebArea", "AXScrollArea"].contains(attr(e, "AXRole") as? String ?? "") || (attr(e, "AXSubrole") as? String) == "AXApplicationLog" {
                var an: CFArray?; AXUIElementCopyAttributeNames(e, &an)
                var ac: CFArray?; AXUIElementCopyActionNames(e, &ac)
                print("ATTRS \((an as? [String]) ?? []) ACTIONS \((ac as? [String]) ?? []) vsb=\(attr(e, "AXVerticalScrollBar").map { "\($0)" } ?? "nil")")
            }
            if val.count > 50 { val = String(val.prefix(50)) + "…" }
            let cl = (attr(e, "AXDOMClassList") as? [String])?.joined(separator: ".") ?? ""
            print(String(repeating: " ", count: d) + "\(attr(e, "AXRole") as? String ?? "")/\(attr(e, "AXSubrole") as? String ?? "") '\(attr(e, "AXRoleDescription") as? String ?? "")' t='\((attr(e, "AXTitle") as? String ?? "").prefix(30))' v='\(val)' id=\(attr(e, "AXDOMIdentifier") as? String ?? "") cl=\(cl) \(fr(e))")
            for k in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { dump(k, d + 1) }
        }
        if ProcessInfo.processInfo.environment["RA_DUMP_ENABLE"] != nil { print("set EUI=\(AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue).rawValue) MAN=\(AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue).rawValue)"); Thread.sleep(forTimeInterval: Double(ProcessInfo.processInfo.environment["RA_DUMP_ENABLE"] ?? "") ?? 2) }
        var ws = (attr(el, "AXWindows") as? [AXUIElement]) ?? []; if ws.isEmpty, let f = attr(el, "AXFocusedWindow") { ws = [f as! AXUIElement] }; print("windows=\(ws.count) pid=\(app.processIdentifier) trusted=\(AXTextSource.isTrusted(prompt: false))")
        for w in ws { print("window frame=\(fr(w))") }   // titles of other windows are not printed
        // "App:title part" or "App:@[x,y wxh]" (a window frame as printed above); no filter = nothing is dumped (never dump unrelated windows).
        for w in ws where parts.count >= 2 && ((attr(w, "AXTitle") as? String ?? "").contains(parts[1]) || (parts[1].hasPrefix("@") && fr(w) == String(parts[1].dropFirst()))) { dump(w, 0) }
        if let out { try? buf.write(toFile: out, atomically: true, encoding: .utf8) } else { Swift.print(buf) }; fflush(stdout); exit(0)
    }
}
