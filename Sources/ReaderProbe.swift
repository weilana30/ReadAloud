import AppKit
import ApplicationServices

/// Debug experiments for book apps (`--probe-kindle <mode> <outfile>`), run from Reader's init on a background thread.
enum ReaderProbe {
    static func startIfRequested() {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--probe-kindle"), i + 2 < a.count else { return }
        let mode = a[i + 1], out = a[i + 2]
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { run(mode: mode, out: out); exit(0) }
    }

    static func log(_ s: String, _ out: String) {
        if let h = FileHandle(forWritingAtPath: out) { h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); try? h.close() }
        else { try? (s + "\n").write(toFile: out, atomically: true, encoding: .utf8) }
    }

    static func run(mode: String, out: String) {
        try? FileManager.default.removeItem(atPath: out)
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == "Kindle" }),
              let t = Reader.windowForApp(pid: app.processIdentifier, name: "Kindle", bundle: app.bundleIdentifier, anySpace: true) else { log("no kindle window", out); return }
        let t0 = Date()
        guard let (el, text) = AXTextSource.largestValueElement(pid: t.pid, windowTitle: t.title, windowFrame: t.frame) else { log("no element", out); return }
        log("find: \(Int(Date().timeIntervalSince(t0) * 1000)) ms, len=\(text.utf16.count)", out)
        var n = 0, tt = Date()
        for _ in 0..<20 { if AXTextSource.stringValue(el) != nil { n += 1 } }
        log("read value x20: \(Int(Date().timeIntervalSince(tt) * 1000 / 20)) ms each", out)
        if mode == "paras" {
            for (i, p) in BookText.paragraphs(text).enumerated() { log("P\(i) [\(p.count)] \(p.prefix(60)) ... \(p.suffix(40))", out) }
        }
        if mode == "turn" {
            // forward 3 turns (right arrow), then back 3 (left arrow); log AX latency of each, plus the distinct values seen in the next 600 ms
            let start = text
            func turn(_ key: CGKeyCode, _ label: String) {
                let before = AXTextSource.stringValue(el) ?? ""
                let tk = Date()
                Reader.postKey(key, pid: t.pid)
                var seen: [(Int, Int)] = [], last = before
                var first: Int?
                while Date().timeIntervalSince(tk) < 0.8 {
                    if let v = AXTextSource.stringValue(el), v != last {
                        let ms = Int(Date().timeIntervalSince(tk) * 1000)
                        seen.append((ms, v.utf16.count)); last = v
                        if first == nil { first = ms }
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                log("\(label): first change \(first.map(String.init) ?? "NONE") ms; changes=\(seen) head='\(last.prefix(25))'", out)
            }
            for k in 1...3 { turn(124, "fwd\(k)"); Thread.sleep(forTimeInterval: 0.7) }
            for k in 1...3 { turn(123, "back\(k)"); Thread.sleep(forTimeInterval: 0.7) }
            log("returned to start page: \((AXTextSource.stringValue(el) ?? "") == start)", out)
        }
        if mode == "attr" {
            var cf = CFRange(location: 0, length: text.utf16.count)
            guard let v = AXValueCreate(.cfRange, &cf) else { return }
            var o: CFTypeRef?
            let err = AXUIElementCopyParameterizedAttributeValue(el, "AXAttributedStringForRange" as CFString, v, &o)
            log("attr err=\(err.rawValue) type=\(o.map { String(describing: CFGetTypeID($0)) } ?? "nil")", out)
            if let a = o as? NSAttributedString {
                var n = 0
                a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { at, r, _ in
                    n += 1
                    if n <= 12 { log("run \(r) keys=\(at.keys.map { String(describing: $0) }) vals=\(at.mapValues { String(describing: $0).prefix(60) })", out) }
                }
                log("runs=\(n)", out)
            }
            // line ranges
            var idx = 0, lines = 0
            while idx < text.utf16.count, lines < 100 {
                var ci = CFIndex(idx)
                guard let iv = AXValueCreate(.cfRange, &ci) else { break }
                _ = iv
                var lr: CFTypeRef?
                let e2 = AXUIElementCopyParameterizedAttributeValue(el, "AXNextLineRangeForIndex" as CFString, NSNumber(value: idx), &lr)
                guard e2 == .success, let l = lr, CFGetTypeID(l) == AXValueGetTypeID() else { log("line err \(e2.rawValue)", out); break }
                var r = CFRange(); AXValueGetValue(l as! AXValue, .cfRange, &r)
                let ns = text as NSString
                log("line \(lines) [\(r.location),\(r.length)] '\(ns.substring(with: NSRange(location: r.location, length: min(r.length, ns.length - r.location))).suffix(14))'", out)
                idx = r.location + r.length; lines += 1
                if r.length == 0 { break }
            }
        }
        if mode == "dump" {
            log(text.replacingOccurrences(of: "\n", with: "⏎\n").replacingOccurrences(of: "\u{00AD}", with: "<SHY>").replacingOccurrences(of: "\u{2028}", with: "<LS>"), out)
            tt = Date()
        }
    }
}
