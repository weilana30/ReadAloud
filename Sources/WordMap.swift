import AppKit
import ApplicationServices

/// One word of on-screen source text. Coordinates are global, top-left origin (CG / AX convention).
struct SourceWord {
    let norm: String           // lowercased letters+digits only
    var rect: CGRect?          // exact word box when known (OCR)
    var fallback: CGRect?      // enclosing element frame (AX)
    var ax: AXUIElement?       // element whose text contains the word (AX, when bounds-for-range may work)
    var range = NSRange(location: 0, length: 0)   // UTF-16 range inside the AX element's text
}

struct WordToken { let text: String; let range: NSRange; let norm: String }
struct WordBox { let range: NSRange; let text: String; var rects: [CGRect]; var approx = false }

/// Per-sentence mapping from character ranges (UTF-16, within the spoken string) to screen rects.
struct SentenceMap {
    let words: [WordBox]       // in sentence order
    let lines: [CGRect]        // sentence context: one rect per visual line (or fallback element frames)
    let exactCount: Int        // words with a precise rect
    var approxCount = 0        // words whose box was interpolated from mapped neighbours
    var span: ClosedRange<Int>?   // source word indices the sentence was aligned to (diagnostics)
    var wordSource: [Int?] = []   // per token: first source word index it was mapped to
    func index(of loc: Int) -> Int? {
        var best: Int?
        for (i, w) in words.enumerated() where w.range.location <= loc { best = i }
        return best
    }
}

enum WordMapper {
    /// Letters+digits only, lowercased; ligatures (fi fl ...) are expanded and accents dropped (NFKD) so OCR/PDF text lines up with spoken text.
    /// Quotes, dashes and soft hyphens are not letters, so they vanish.
    static func norm(_ s: String) -> String {
        var plain = true
        for u in s.utf8 where u >= 0x80 { plain = false; break }
        let t = plain ? s : s.decomposedStringWithCompatibilityMapping
        return String(t.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Edit distance within 1 (2 for words of 8+ letters), for tolerating OCR misreads; words under 4 letters must match exactly.
    static func near(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        guard min(x.count, y.count) >= 4, abs(x.count - y.count) <= 2 else { return false }
        let lim = (x.count >= 8 && y.count >= 8) ? 2 : 1
        guard abs(x.count - y.count) <= lim else { return false }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + [Int](repeating: 0, count: y.count)
            var rowMin = cur[0]
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > lim { return false }
            prev = cur
        }
        return prev[y.count] <= lim
    }

    private static let wordRegex = try! NSRegularExpression(pattern: "\\S+")

    static func tokenize(_ s: String) -> [WordToken] {
        let ns = s as NSString
        return wordRegex.matches(in: s, range: NSRange(location: 0, length: ns.length)).map {
            let t = ns.substring(with: $0.range)
            return WordToken(text: t, range: $0.range, norm: norm(t))
        }
    }

    /// Source words for a piece of text (skipping punctuation-only tokens), `offset` shifts ranges (AX leading whitespace).
    static func sourceWords(_ text: String, offset: Int = 0, ax: AXUIElement? = nil, fallback: CGRect? = nil) -> [SourceWord] {
        tokenize(text).filter { !$0.norm.isEmpty }.map {
            SourceWord(norm: $0.norm, rect: nil, fallback: fallback, ax: ax, range: NSRange(location: $0.range.location + offset, length: $0.range.length))
        }
    }

    /// For each token, the indices of the source words it covers (empty = no match). Sequential alignment on normalised text
    /// (exact, then edit distance 1-2 for longer words, which tolerates OCR misreads); a re-joined hyphenated word covers both pieces,
    /// and a source word holding several tokens (em-dash joins) is shared by them.
    /// `from` is the expected start (word index): the anchor is the first match at or after it, else the match nearest to it
    /// (never simply the first on the page, which is wrong when the same phrase occurs earlier).
    static func align(_ tokens: [WordToken], _ W: [SourceWord], from: Int = 0) -> [[Int]] {
        var out = [[Int]](repeating: [], count: tokens.count)
        let real = tokens.indices.filter { !tokens[$0].norm.isEmpty }
        guard !real.isEmpty, !W.isEmpty else { return out }
        func eq(_ a: String, _ b: String) -> Bool { a == b || near(a, b) }
        // Anchor: first token (within the first few) whose next few tokens line up with some run of source words.
        var start: (a: Int, p: Int)?
        let hint = min(max(from, 0), W.count)
        let fwd = Array(hint..<W.count), back = Array((0..<hint).reversed())   // nearest first in each direction
        // Positions at or after the hint are tried (all strengths) before any earlier one: the expected position wins over a higher-scoring
        // earlier copy of the same phrase. Weak (single word) anchors are the last resort.
        for (order, need) in [(fwd, 3), (fwd, 2), (back, 3), (back, 2), (fwd, 1), (back, 1)] where start == nil {
            for a in 0..<min(8, real.count) {
                let span = min(4, real.count - a)
                guard span >= need else { continue }
                var best = 0, bestP = -1
                for p in order {
                    var sc = 0
                    for k in 0..<span where p + k < W.count && eq(W[p + k].norm, tokens[real[a + k]].norm) { sc += 1 }
                    if sc > best { best = sc; bestP = p }
                    if sc == span { break }
                }
                if best >= need, bestP >= 0, need > 1 || tokens[real[a]].norm.count >= 5 { start = (a, bestP); break }
            }
        }
        guard let st = start else { return out }
        var j = st.p
        // Tokens before the anchor sit just before it in the source.
        var q = j - 1
        for ti in real[0..<st.a].reversed() where q >= 0 && eq(W[q].norm, tokens[ti].norm) { out[ti] = [q]; q -= 1 }
        var ri = st.a
        while ri < real.count {
            let ti = real[ri]; ri += 1
            let t = tokens[ti]
            guard j < W.count else { break }
            if W[j].norm == t.norm { out[ti] = [j]; j += 1; continue }
            // The token spans several source words (line-break hyphen, a word split by OCR).
            var acc = W[j].norm, k = j
            while acc.count < t.norm.count && k + 1 < W.count { k += 1; acc += W[k].norm }
            if k > j, eq(acc, t.norm) { out[ti] = Array(j...k); j = k + 1; continue }
            // One source word holds this token and the following ones ("lamp\u{2014}and" read as two words).
            if W[j].norm.count > t.norm.count, W[j].norm.hasPrefix(t.norm) {
                var rest = String(W[j].norm.dropFirst(t.norm.count)), r2 = ri
                var shared: [Int] = []
                while !rest.isEmpty, r2 < real.count, rest.hasPrefix(tokens[real[r2]].norm) {
                    shared.append(real[r2]); rest = String(rest.dropFirst(tokens[real[r2]].norm.count)); r2 += 1
                }
                if rest.isEmpty, !shared.isEmpty {
                    out[ti] = [j]; for s in shared { out[s] = [j] }
                    ri = r2; j += 1; continue
                }
            }
            if near(W[j].norm, t.norm) { out[ti] = [j]; j += 1; continue }
            // The page lacks this token if the next token matches the current source word.
            if ri < real.count, eq(W[j].norm, tokens[real[ri]].norm) { continue }
            // Extra source words in between (footnote marks, page furniture): look ahead.
            if let m = (j + 1..<min(W.count, j + 6)).first(where: { eq(W[$0].norm, t.norm) }) { out[ti] = [m]; j = m + 1; continue }
            // One-for-one misread: the source word after the current one matches the next token.
            guard ri < real.count else { break }
            if j + 1 < W.count, eq(W[j + 1].norm, tokens[real[ri]].norm) { j += 1 }
        }
        return out
    }

    /// Gives boxes to words the page text could not be matched to, from their mapped neighbours: words in a gap are laid out along
    /// the neighbours' line in proportion to their length; across a line break, the rest of the first line then the start of the next.
    /// Returns how many words were filled in.
    static func interpolate(_ boxes: inout [WordBox]) -> Int {
        guard boxes.contains(where: { !$0.rects.isEmpty }) else { return 0 }
        let n = boxes.count
        var filled = 0
        let mapped = boxes.flatMap(\.rects)
        func extent(_ r: CGRect) -> (lo: CGFloat, hi: CGFloat) {
            var lo = r.minX, hi = r.maxX
            for q in mapped where abs(q.midY - r.midY) < r.height * 0.6 { lo = min(lo, q.minX); hi = max(hi, q.maxX) }
            return (lo, hi)
        }
        let chars = boxes.reduce(0) { $0 + ($1.rects.isEmpty ? 0 : max(1, norm($1.text).count)) }
        let avgChar = chars > 0 ? mapped.reduce(0) { $0 + $1.width } / CGFloat(chars) : 6
        var i = 0
        while i < n {
            guard boxes[i].rects.isEmpty else { i += 1; continue }
            var j = i
            while j < n, boxes[j].rects.isEmpty { j += 1 }
            let run = (i..<j).filter { !norm(boxes[$0].text).isEmpty }
            defer { i = j }
            guard !run.isEmpty else { continue }
            let prev = i > 0 ? boxes[i - 1].rects.last : nil, next = j < n ? boxes[j].rects.first : nil
            let wts = run.map { CGFloat(max(1, norm(boxes[$0].text).count)) }
            let tot = wts.reduce(0, +)
            // Row segments between the neighbours: (row rect, x0, x1).
            var segs: [(CGRect, CGFloat, CGFloat)] = []
            if let p = prev, let q = next {
                if abs(p.midY - q.midY) < max(p.height, q.height) * 0.6 { segs = [(p, p.maxX, q.minX)] }
                else { segs = [(p, p.maxX, extent(p).hi), (q, extent(q).lo, q.minX)] }
            } else if let p = prev { segs = [(p, p.maxX, max(p.maxX + avgChar * tot, extent(p).hi))] }
            else if let q = next { segs = [(q, min(q.minX - avgChar * tot, extent(q).lo), q.minX)] }
            let lens = segs.map { max(0, $0.2 - $0.1) }, all = lens.reduce(0, +)
            guard all > 1 else { continue }
            var acc: CGFloat = 0
            for (k, w) in zip(run, wts) {
                let a = acc / tot * all, b = (acc + w) / tot * all
                acc += w
                var off: CGFloat = 0, best: CGRect?
                for (si, sg) in segs.enumerated() {
                    let lo = max(a, off), hi = min(b, off + lens[si])
                    if hi > lo + 0.5 {
                        let r = CGRect(x: sg.1 + lo - off, y: sg.0.minY, width: hi - lo, height: sg.0.height)
                        if best == nil || r.width > best!.width { best = r }
                    }
                    off += lens[si]
                }
                if let r = best { boxes[k].rects = [r.insetBy(dx: 0.5, dy: 0)]; boxes[k].approx = true; filled += 1 }
            }
        }
        return filled
    }

    /// Builds the map for one sentence. May call Accessibility (slow): run off the main thread.
    static func build(sentence: String, words: [SourceWord], fallbackFrame: CGRect?, from: Int = 0) -> SentenceMap {
        let toks = tokenize(sentence)
        let al = align(toks, words, from: from)
        var boxes: [WordBox] = [], exact = 0
        var usedFallback: [CGRect] = []
        var live: [CFHashCode: CGRect] = [:]   // current element frames: scrolling pages move their elements, so the captured frames go stale
        for (i, t) in toks.enumerated() {
            var rects: [CGRect] = []
            for wi in al[i] {
                let w = words[wi]
                if let r = w.rect { rects.append(r) }
                else if let r = axRect(w, live: liveFrame(w, &live)) { rects.append(r) }
                else if let f = liveFrame(w, &live) ?? w.fallback, !usedFallback.contains(f) { usedFallback.append(f) }
            }
            if !rects.isEmpty { exact += 1 }
            boxes.append(WordBox(range: t.range, text: t.text, rects: rects))
        }
        let approx = interpolate(&boxes)
        var lines: [CGRect] = []
        for r in boxes.flatMap(\.rects) {
            if let l = lines.last, abs(l.midY - r.midY) < max(l.height, r.height) * 0.6 { lines[lines.count - 1] = l.union(r) }
            else { lines.append(r) }
        }
        if lines.isEmpty { lines = usedFallback.isEmpty ? (fallbackFrame.map { [$0] } ?? []) : usedFallback }
        var m = SentenceMap(words: boxes, lines: lines, exactCount: exact)
        let flat = al.flatMap { $0 }
        if let lo = flat.min(), let hi = flat.max() { m.span = lo...hi }
        m.wordSource = al.map { $0.first }
        m.approxCount = approx
        return m
    }

    private static func liveFrame(_ w: SourceWord, _ cache: inout [CFHashCode: CGRect]) -> CGRect? {
        guard let el = w.ax else { return nil }
        let k = CFHash(el)
        if let f = cache[k] { return f }
        AXUIElementSetMessagingTimeout(el, 0.3)
        guard let f = AXTextSource.frame(of: el) else { return nil }
        cache[k] = f
        return f
    }

    /// kAXBoundsForRange for a word inside an AX text element; nil when unsupported or implausible.
    /// `live` is the element's current frame (it moves when the page scrolls); the frame captured with the text is used when not given.
    static func axRect(_ w: SourceWord, live: CGRect? = nil) -> CGRect? {
        guard let el = w.ax else { return nil }
        var cf = CFRange(location: w.range.location, length: w.range.length)
        guard let v = AXValueCreate(.cfRange, &cf) else { return nil }
        AXUIElementSetMessagingTimeout(el, 0.3)
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, v, &out) == .success,
              let o = out, CFGetTypeID(o) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(o as! AXValue, .cgRect, &r), r.width > 1, r.height > 1, r.height < 120 else { return nil }
        if let f = live ?? w.fallback, !f.insetBy(dx: -6, dy: -6).contains(r) { return nil }
        return r
    }
}

extension WordMapper {
    /// Fake page: one word box per word, x = 10 * word index, so a box identifies the source word it came from.
    private static func fakePage(_ sentences: [String]) -> [SourceWord] {
        var out: [SourceWord] = []
        for w in sentences.flatMap({ sourceWords($0) }) {
            var x = w; x.rect = CGRect(x: CGFloat(out.count) * 10, y: 0, width: 9, height: 12); out.append(x)
        }
        return out
    }

    /// Hidden check (`--selftest-align`): text repeated earlier on the page must map to its own copy, at sentence and at word level,
    /// including a Kindle page whose word boxes arrive after the sentences were queued.
    static func selfTestRepeats() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool, _ detail: @autoclosure () -> String = "") {
            appLog("selftest-align: \(name) -> \(pass ? "PASS" : "FAIL") \(pass ? "" : detail())")
            if !pass { ok = false }
        }
        // 1. Repeated sentences.
        let page = ["Go for a walk in the morning.", "Birds sing in the morning.", "Tea is nice.", "Go for a walk in the morning.", "Birds sing in the morning."]
        let words = page.flatMap { sourceWords($0) }
        let starts = Reader.sentenceStarts(page, words: words)
        check("repeated sentences", starts == [0, 7, 12, 15, 22], "starts=\(starts)")
        // 2. Word level: every token of the second copy maps to the second copy, by position (the, and, a repeated name).
        let s1 = "The cat and the dog and the bird sat with Anna and the bear."
        let rep = ["Intro words here.", s1, "Something else entirely happened next.", s1, "Anna and the bear left."]
        let fp = fakePage(rep)
        let st = Reader.sentenceStarts(rep, words: fp)
        let copy2 = st[3]
        let m = build(sentence: s1, words: fp, fallbackFrame: nil, from: copy2)
        let idx = m.words.compactMap { $0.rects.first.map { Int($0.minX / 10) } }
        let want = Array(copy2..<(copy2 + 14))
        check("word-level repeats (second copy)", idx == want, "got \(idx) want \(want) starts=\(st)")
        // The sentence tail repeated at the end of the page ("Anna and the bear") belongs to the last sentence, not to the copies above.
        let last = build(sentence: rep[4], words: fp, fallbackFrame: nil, from: st[4])
        check("tail phrase", last.words.first?.rects.first.map { Int($0.minX / 10) } == st[4], "start=\(st[4]) first=\(String(describing: last.words.first?.rects.first))")
        // 3. An OCR misread in the true copy must not send the sentence to an exact earlier copy.
        var noisy = fp
        let t = tokenize(s1)
        let a = copy2 + 1   // "cat" -> misread
        noisy[a] = SourceWord(norm: "cxt", rect: noisy[a].rect)
        _ = t
        let mn = build(sentence: s1, words: noisy, fallbackFrame: nil, from: copy2)
        let ix = mn.words.compactMap { $0.rects.first.map { Int($0.minX / 10) } }
        check("misread does not pull to the earlier copy", ix.allSatisfy { $0 >= copy2 } && !ix.isEmpty, "got \(ix)")
        // 4. Appended page whose first sentences are overlap that is not queued: a repeat of an overlap sentence must align after it.
        let pg = ["Rain fell all night.", "Rain fell all night.", "Then it stopped."]
        let pw = fakePage(pg)
        let st4 = Reader.sentenceStarts(Array(pg.dropFirst()), words: pw, lead: [pg[0]])
        check("overlap lead", st4 == [4, 8], "starts=\(st4)")
        // 5. Kindle: sentences queued before the OCR boxes exist, then the boxes arrive.
        let r = Reader.shared
        r.meta = []; r.chunkLead = [:]; r.chunkNo = 1
        let pgs = ["It was the best of times.", "Go for a walk in the morning.", "Tea is nice.", "Go for a walk in the morning."]
        let items: [QItem] = pgs.map { ($0, 0, nil, false) }
        r.register(items, Chunk(paras: pgs, frames: [], source: "axbook", words: [], win: .zero))
        let before = r.meta.map(\.wordStart)
        r.applyBookWords(1, fakePage(pgs), CGRect(x: 0, y: 0, width: 800, height: 600), tag: "selftest", since: Date())
        let after = r.meta.map(\.wordStart)
        check("axbook late boxes", before == [0, 0, 0, 0] && after == [0, 6, 13, 16], "before=\(before) after=\(after)")
        r.meta = []; r.chunkLead = [:]; r.chunkNo = 0
        appLog("selftest-align: \(ok ? "PASS" : "FAIL")")
        return ok
    }
}
