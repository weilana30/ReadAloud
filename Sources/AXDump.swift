import AppKit
import ApplicationServices

/// Debug: `--dump-tree "Safari:title part"` prints the window's AX tree (role/subrole/description/title/value/DOM id+class/frame).
enum AXDump {
    static func run(spec: String, out: String?) {
        var buf = ""
        func print(_ s: String) { buf += s + "\n" }
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == parts[0] }) else { print("app not running"); exit(1) }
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
            if val.count > 50 { val = String(val.prefix(50)) + "…" }
            let cl = (attr(e, "AXDOMClassList") as? [String])?.joined(separator: ".") ?? ""
            print(String(repeating: " ", count: d) + "\(attr(e, "AXRole") as? String ?? "")/\(attr(e, "AXSubrole") as? String ?? "") '\(attr(e, "AXRoleDescription") as? String ?? "")' t='\((attr(e, "AXTitle") as? String ?? "").prefix(30))' v='\(val)' id=\(attr(e, "AXDOMIdentifier") as? String ?? "") cl=\(cl) \(fr(e))")
            for k in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { dump(k, d + 1) }
        }
        var ws = (attr(el, "AXWindows") as? [AXUIElement]) ?? []; if ws.isEmpty, let f = attr(el, "AXFocusedWindow") { ws = [f as! AXUIElement] }; print("windows=\(ws.count) pid=\(app.processIdentifier) trusted=\(AXTextSource.isTrusted(prompt: false))")
        for w in ws where parts.count < 2 || (attr(w, "AXTitle") as? String ?? "").contains(parts[1]) { dump(w, 0) }
        if let out { try? buf.write(toFile: out, atomically: true, encoding: .utf8) } else { Swift.print(buf) }; fflush(stdout); exit(0)
    }
}
