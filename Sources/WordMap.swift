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
struct WordBox { let range: NSRange; let text: String; let rects: [CGRect] }

/// Per-sentence mapping from character ranges (UTF-16, within the spoken string) to screen rects.
struct SentenceMap {
    let words: [WordBox]       // in sentence order
    let lines: [CGRect]        // sentence context: one rect per visual line (or fallback element frames)
    let exactCount: Int        // words with a precise rect
    func index(of loc: Int) -> Int? {
        var best: Int?
        for (i, w) in words.enumerated() where w.range.location <= loc { best = i }
        return best
    }
}

enum WordMapper {
    static func norm(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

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

    /// For each token, the indices of the source words it covers (empty = no match). Sequential alignment on normalised text;
    /// a re-joined hyphenated word covers both pieces.
    /// `from` is the expected start (word index): the anchor is the first match at or after it, else the match nearest to it
    /// (never simply the first on the page, which is wrong when the same phrase occurs earlier).
    static func align(_ tokens: [WordToken], _ W: [SourceWord], from: Int = 0) -> [[Int]] {
        var out = [[Int]](repeating: [], count: tokens.count)
        let real = tokens.indices.filter { !tokens[$0].norm.isEmpty }
        guard !real.isEmpty, !W.isEmpty else { return out }
        // Find an anchor: first token (within the first few) whose next few tokens line up with some run of source words.
        var start: (a: Int, p: Int)?
        outer: for a in 0..<min(8, real.count) {
            let need = min(3, real.count - a)
            var best = 0, bestP = -1
            let hint = min(max(from, 0), W.count)
            // Forward from the hint first (a full match ends the search), then backwards from it, nearest first.
            for p in Array(hint..<W.count) + Array((0..<hint).reversed()) {
                var sc = 0
                for k in 0..<min(4, real.count - a) where p + k < W.count && W[p + k].norm == tokens[real[a + k]].norm { sc += 1 }
                if sc > best { best = sc; bestP = p }
                if sc == min(4, real.count - a) && p >= hint { break }
            }
            if best >= need && bestP >= 0 { start = (a, bestP); break outer }
        }
        guard let st = start else { return out }
        var j = st.p
        for ti in real[st.a...] {
            let t = tokens[ti]
            guard j < W.count else { break }
            if W[j].norm == t.norm { out[ti] = [j]; j += 1; continue }
            var acc = W[j].norm, k = j
            while acc.count < t.norm.count && k + 1 < W.count { k += 1; acc += W[k].norm }
            if acc == t.norm { out[ti] = Array(j...k); j = k + 1; continue }
            if let m = (j + 1..<min(W.count, j + 4)).first(where: { W[$0].norm == t.norm }) { out[ti] = [m]; j = m + 1 }
        }
        return out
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
        var lines: [CGRect] = []
        for r in boxes.flatMap(\.rects) {
            if let l = lines.last, abs(l.midY - r.midY) < max(l.height, r.height) * 0.6 { lines[lines.count - 1] = l.union(r) }
            else { lines.append(r) }
        }
        if lines.isEmpty { lines = usedFallback.isEmpty ? (fallbackFrame.map { [$0] } ?? []) : usedFallback }
        return SentenceMap(words: boxes, lines: lines, exactCount: exact)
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
    /// Hidden check (`--selftest-align`): sentences repeated earlier on the page must map to their own copy, not the first.
    static func selfTestRepeats() -> Bool {
        let page = ["Go for a walk in the morning.", "Birds sing in the morning.", "Tea is nice.", "Go for a walk in the morning.", "Birds sing in the morning."]
        let words = page.flatMap { sourceWords($0) }
        let starts = Reader.sentenceStarts(page, words: words)
        let want = [0, 7, 12, 15, 22]
        let ok = starts == want
        appLog("selftest-align: starts=\(starts) expected=\(want) -> \(ok ? "PASS" : "FAIL")")
        return ok
    }
}
