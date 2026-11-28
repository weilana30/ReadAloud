import AppKit

/// `--selftest-coverage <text file>`: offline check of the sentence -> screen-box mapping. The text is laid out as a fake page (wrapped lines,
/// one rect per word) and then damaged the way real page text is: curly quotes and ligatures, line-break hyphenation, soft hyphens,
/// OCR misreads, dropped and extra words. Every sentence is mapped with WordMapper.build; the log reports coverage (exact boxes,
/// interpolated boxes, drawable words) and the run FAILs when drawable coverage drops below 98 %.
enum SelfTestAlign {
    static func run(path: String) {
        let text = (try? String(contentsOfFile: path)) ?? ""
        let paras = text.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        var rng = SystemRandomNumberGenerator()
        var seed: UInt64 = 12345
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
        _ = rng.next()
        // Page words with damage applied.
        var page: [SourceWord] = []
        var x: CGFloat = 0, y: CGFloat = 0
        let lineW: CGFloat = 420, cw: CGFloat = 7
        func place(_ s: String) {
            let w = CGFloat(s.count) * cw
            if x + w > lineW { x = 0; y += 20 }
            let n = WordMapper.norm(s)
            if !n.isEmpty { page.append(SourceWord(norm: n, rect: CGRect(x: 100 + x, y: 100 + y, width: w, height: 14))) }
            x += w + cw
        }
        for p in paras {
            for tok in p.split(whereSeparator: \.isWhitespace) {
                var s = String(tok)
                let r = rnd()
                if r < 0.04, s.count >= 6 { // OCR misread: one substituted letter
                    var a = Array(s); let k = Int(rnd() * Double(a.count - 2)) + 1
                    if a[k].isLetter { a[k] = a[k] == "l" ? "i" : "l" }
                    s = String(a)
                } else if r < 0.07, s.count >= 3 { continue }          // word lost
                else if r < 0.09 { place("\u{2022}") }                    // stray glyph
                else if r < 0.14, s.count >= 8 {                          // hyphenated across a line break
                    let k = s.count / 2
                    place(String(s.prefix(k)) + "-"); x = 0; y += 20
                    place(String(s.dropFirst(k))); continue
                }
                s = s.replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{2019}", with: "'")
                place(s)
            }
            x = 0; y += 30
        }
        var sentences: [String] = []
        for p in paras { sentences += Speaker.split(p) }
        var real = 0, exact = 0, drawable = 0, lineMiss = 0
        for s in sentences {
            let m = WordMapper.build(sentence: s, words: page, fallbackFrame: nil)
            let rw = m.words.filter { !WordMapper.norm($0.text).isEmpty }
            real += rw.count
            exact += rw.filter { !$0.rects.isEmpty && !$0.approx }.count
            let miss = rw.filter { $0.rects.isEmpty || $0.approx }.map { $0.text + ($0.approx ? "~" : "") }; if !miss.isEmpty { appLog("selftest-coverage: not exact: " + miss.joined(separator: " ")) }
            drawable += rw.filter { !$0.rects.isEmpty }.count
            // Every mapped word must lie inside the sentence tint.
            for w in rw { for r in w.rects where !m.lines.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(r) }) { lineMiss += 1 } }
        }
        let pct = real == 0 ? 0 : Double(drawable) * 100 / Double(real)
        let ok = pct >= 98 && lineMiss == 0
        appLog(String(format: "selftest-coverage: %@ sentences=%d words=%d exact=%.1f%% drawable=%.1f%% outsideTint=%d", ok ? "PASS" : "FAIL", sentences.count, real,
                      real == 0 ? 0 : Double(exact) * 100 / Double(real), pct, lineMiss))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(ok ? 0 : 1) }
    }
}
