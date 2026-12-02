import AppKit
import ApplicationServices

/// ⌥-click a word in the window being read: continue from the start of that word's sentence.
extension Reader {
    /// Called on the main thread for every ⌥-click. Returns true when the click landed on a mapped word (so the event can be swallowed).
    /// `plain`: a plain click in "Click to jump" mode (otherwise ⌥-click).
    func optionClick(at p: CGPoint, plain: Bool = false) -> Bool {
        appLog("click-jump: \(plain ? "click" : "⌥-click") at \(Int(p.x)),\(Int(p.y))")
        guard !Reader.pointInOwnWindow(p),
               let speaker, readingApp != nil, let t = target, speaker.loadGeneration == speakerGen, speaker.sentenceCount > 0,
              let cur = Reader.currentWindow(t), cur.frame.contains(p), Reader.topWindowID(at: p) == t.windowID, !fetching else {
            let cw = target.flatMap { Reader.currentWindow($0) }
            appLog("click-jump: ignored (outside the reading window, covered, or nothing loaded): own=\(Reader.pointInOwnWindow(p)) speaker=\(speaker != nil) reading=\(readingApp != nil) target=\(target?.windowID ?? 0) window=\(cw.map { "\($0.frame)" } ?? "nil") top=\(Reader.topWindowID(at: p).map(String.init) ?? "nil") fetching=\(fetching)")
            return false
        }
        if let (i, w) = sentence(at: p, pid: t.pid) {
            appLog("jump: click on '\(w)' → sentence \(i) '\(meta[i].text.prefix(48))'")
            speaker.jump(to: i)
            return true
        }
        refetchJump(at: p, t: cur)   // not in the loaded text (scrolled?): re-read what is visible
        return false
    }

    /// Queue index of the sentence containing the word under `p` (within the on-screen chunk; on a scrolling page any fetched chunk), with the word's normalised text.
    /// Word boxes are read from Accessibility at click time, so they follow the page after our own scrolling.
    private func sentence(at p: CGPoint, pid: pid_t) -> (Int, String)? {
        let chunks = followMode ? Array(Set(meta.map(\.chunk))).sorted() : [onScreenChunk]
        for ch in chunks {
            let idxs = meta.indices.filter { meta[$0].chunk == ch }
            guard let f = idxs.first else { continue }
            let words = meta[f].words
            guard let wi = Reader.hitWord(p, words: words, pid: pid, anchor: meta[f].anchor, tag: "chunk \(ch): "), let k = sentenceIndex(ofWord: wi, in: idxs) else { continue }
            return (k, words[wi].norm)
        }
        return nil
    }

    /// Queue index of the sentence that owns source word `wi` of the chunk whose queue items are `idxs`. Uses the word position each
    /// sentence was aligned to when it was queued (`wordStart`: sequential, aware of skipped lead sentences), not a fresh text search,
    /// so repeated phrases and skipped text cannot shift the answer.
    func sentenceIndex(ofWord wi: Int, in idxs: [Int]) -> Int? {
        guard let first = idxs.first, wi >= meta[first].wordStart else { return nil }   // before the queued text
        var k = first
        for i in idxs where meta[i].wordStart <= wi { k = i }
        if k == idxs.last {   // after the final queued sentence: only its own words belong to it
            let n = WordMapper.tokenize(meta[k].text).filter { !$0.norm.isEmpty }.count
            if wi >= meta[k].wordStart + n + 2 { return nil }
        }
        return k
    }

    private func refetchJump(at p: CGPoint, t: ReadTarget) {
        let g = gen
        Task.detached {
            guard let c = await Reader.fetchChunk(t), let wi = Reader.hitWord(p, words: c.words, pid: t.pid, anchor: c.anchor, tag: "refetch: ") else {
                appLog("jump: click at \(Int(p.x)),\(Int(p.y)) is not on a readable word"); return
            }
            let fp = await Reader.fingerprint(t, source: c.source)
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                appLog("jump: click on '\(c.words[wi].norm)' is outside the loaded text; re-reading the visible page")
                self.target = t
                self.begin(c, fp: fp, useSaved: false, startWord: wi)
            }
        }
    }

    // MARK: Hit testing

    /// True when `p` (global top-left coordinates) is inside one of our own visible windows that takes mouse events (popover, control bar).
    static func pointInOwnWindow(_ p: CGPoint) -> Bool {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return NSApp.windows.contains { w in
            w.isVisible && !w.ignoresMouseEvents && w.alphaValue > 0.1 &&
            CGRect(x: w.frame.minX, y: top - w.frame.maxY, width: w.frame.width, height: w.frame.height).contains(p)
        }
    }

    /// Front-most normal window at `p` (ignores our own click-through panels).
    static func topWindowID(at p: CGPoint) -> CGWindowID? {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let me = ProcessInfo.processInfo.processIdentifier
        for d in list where (d[kCGWindowLayer as String] as? Int) == 0 {
            guard let w = windowInfo(d), w.pid != me, w.frame.contains(p), ((d[kCGWindowAlpha as String] as? Double) ?? 1) > 0.1 else { continue }
            return w.id
        }
        return nil
    }

    /// How far boxes captured at `anchor` have moved (scroll + window move) by now; zero without a tracked anchor.
    static func liveShift(_ anchor: ScrollTracker.Sample?) -> (dx: CGFloat, dy: CGFloat, viewport: CGRect?) {
        guard let a = anchor, let t = ScrollTracker.shared.latest else { return (0, 0, nil) }
        return (t.origin.x - a.origin.x, t.origin.y - a.origin.y + (t.rel - a.rel), t.viewport)
    }

    /// Index into `words` of the word at `p` (global top-left coordinates), judged against where things are right now:
    /// static boxes (PDF file mapping, OCR) are moved by what the page/window did since `anchor` and must be on screen (inside the
    /// live viewport); AX words are looked up live (element under the point + character offset), never from boxes captured earlier.
    static func hitWord(_ p: CGPoint, words: [SourceWord], pid: pid_t, anchor: ScrollTracker.Sample? = nil, tag: String = "") -> Int? {
        let sh = liveShift(anchor)
        var best: (i: Int, d: CGFloat)?
        for (i, w) in words.enumerated() {
            guard var r = w.rect else { continue }
            r = r.offsetBy(dx: sh.dx, dy: sh.dy)
            if let vp = sh.viewport, !vp.contains(CGPoint(x: r.midX, y: r.midY)) { continue }   // scrolled out of view
            let dy = max(r.minY - 2 - p.y, 0, p.y - (r.maxY + 2))
            let dx = max(r.minX - p.x, 0, p.x - r.maxX)
            if dy == 0, dx <= 12, dx < (best?.d ?? .infinity) { best = (i, dx) }
        }
        if let b = best {
            if anchor != nil { appLog("click-jump: \(tag)live box hit word \(b.i) '\(words[b.i].norm)' (page shift \(Int(sh.dx)),\(Int(sh.dy)); click \(Int(p.x)),\(Int(p.y)))") }
            return b.i
        }
        return axHitWord(p, words: words, pid: pid, tag: tag)
    }

    private static func axHitWord(_ p: CGPoint, words: [SourceWord], pid: pid_t, tag: String) -> Int? {
        guard words.contains(where: { $0.ax != nil }), AXTextSource.isTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, let el = hit else { return nil }
        var mine = words.indices.filter { words[$0].ax.map { CFEqual($0, el) } ?? false }
        if mine.isEmpty {
            // The hit element is a wrapper (link, span group) or another node of the same text: use the words whose element is on screen
            // under the point right now, then the word whose live box contains it.
            var seen: [(AXUIElement, CGRect?)] = []
            var live: [Int: CGRect] = [:]
            for i in words.indices {
                guard let e = words[i].ax else { continue }
                let f: CGRect?
                if let k = seen.first(where: { CFEqual($0.0, e) }) { f = k.1 } else { f = AXTextSource.frame(of: e); seen.append((e, f)) }
                if let f, f.insetBy(dx: -2, dy: -2).contains(p) { mine.append(i); live[i] = f }
            }
            guard !mine.isEmpty else { return nil }
            let hits = mine.filter { WordMapper.axRect(words[$0], live: live[$0]).map { $0.insetBy(dx: -3, dy: -2).contains(p) } ?? false }
            if let h = hits.first { appLog("click-jump: \(tag)live word box hit \(h) '\(words[h].norm)' at \(Int(p.x)),\(Int(p.y))"); return h }
            return nil
        }
        AXUIElementSetMessagingTimeout(el, 0.25)
        var pt = p, out: CFTypeRef?
        if let v = AXValueCreate(.cgPoint, &pt),
           AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForPositionParameterizedAttribute as CFString, v, &out) == .success,
           let o = out, CFGetTypeID(o) == AXValueGetTypeID() {
            var r = CFRange()
            if AXValueGetValue(o as! AXValue, .cfRange, &r) {
                var i = mine.last(where: { words[$0].range.location <= r.location }) ?? mine.first!
                var how = "offset \(r.location)"
                // Some engines (Gecko) report offsets a few characters off: prefer the neighbouring word whose live box holds the point.
                if let k = mine.firstIndex(of: i) {
                    let near = mine[max(0, k - 4)...min(mine.count - 1, k + 4)].sorted { abs($0 - i) < abs($1 - i) }
                    if let b = near.first(where: { WordMapper.axRect(words[$0]).map { $0.insetBy(dx: -1, dy: -2).contains(p) } ?? false }), b != i { how += ", live box → \(b)"; i = b }
                }
                // Chromium reports offset 0 for a point anywhere in a static text: take the word of this text whose live box holds the point.
                if [.chromium, .electron].contains(AXAccess.kind(pid: pid)),
                   !(WordMapper.axRect(words[i]).map { $0.insetBy(dx: -1, dy: -2).contains(p) } ?? false),
                   let b = mine.first(where: { WordMapper.axRect(words[$0]).map { $0.insetBy(dx: -1, dy: -2).contains(p) } ?? false }) { how += ", Chromium: live box → \(b)"; i = b }
                appLog("click-jump: \(tag)AX range-for-position at \(Int(p.x)),\(Int(p.y)) → \(how) → word \(i) '\(words[i].norm)'")
                return i
            }
        }
        // No range lookup: compare against per-word bounds instead.
        return mine.first { i in WordMapper.axRect(words[i], live: words[i].ax.flatMap { AXTextSource.frame(of: $0) }).map { $0.insetBy(dx: -3, dy: -2).contains(p) } ?? false }
    }

    /// Word index where each sentence starts: sentences are aligned to the word list in reading order, each searched only
    /// from where the previous one ended, so a phrase repeated earlier on the page is never matched in place of this copy.
    /// `lead`: sentences that precede `texts` on the page but are not queued (already-read overlap, skipped by pick-start/resume); they only advance the cursor.
    static func sentenceStarts(_ texts: [String], words: [SourceWord], lead: [String] = []) -> [Int] {
        var cursor = 0
        func place(_ s: String) -> Int {
            guard cursor < words.count else { return cursor }
            let al = WordMapper.align(WordMapper.tokenize(s), words, from: cursor).flatMap { $0 }
            guard let lo = al.min(), let hi = al.max(), lo >= cursor else { return cursor }
            cursor = hi + 1
            return lo
        }
        for s in lead { _ = place(s) }
        return texts.map(place)
    }

    /// Sentence (index into `texts`) that owns source word `wi`; sentences are aligned to the word list in reading order.
    static func sentenceOfWord(_ wi: Int, texts: [String], words: [SourceWord]) -> Int? {
        var cursor = 0, firstLo: Int?
        for (k, s) in texts.enumerated() where cursor < words.count {
            let al = WordMapper.align(WordMapper.tokenize(s), Array(words[cursor...])).flatMap { $0 }
            guard let hi = al.max(), let lo = al.min() else { continue }
            if firstLo == nil { firstLo = cursor + lo; if wi < cursor + lo { return nil } }   // before the queued text
            cursor += hi + 1
            if wi < cursor { return k }
        }
        return nil
    }
}
