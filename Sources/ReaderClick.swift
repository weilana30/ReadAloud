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
            appLog("click-jump: ignored (outside the reading window, covered, or nothing loaded)"); return false
        }
        if let (i, w) = sentence(at: p, pid: t.pid) {
            appLog("jump: click on '\(w)' → sentence \(i)")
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
            guard let wi = Reader.hitWord(p, words: words, pid: pid), let k = Reader.sentenceOfWord(wi, texts: idxs.map { meta[$0].text }, words: words) else { continue }
            return (idxs[k], words[wi].norm)
        }
        return nil
    }

    private func refetchJump(at p: CGPoint, t: ReadTarget) {
        let g = gen
        Task.detached {
            guard let c = await Reader.fetchChunk(t), let wi = Reader.hitWord(p, words: c.words, pid: t.pid) else {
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

    /// Index into `words` of the word at `p`: exact OCR box, else nearest on the same line within 12 pt, else an AX character lookup.
    static func hitWord(_ p: CGPoint, words: [SourceWord], pid: pid_t) -> Int? {
        var best: (i: Int, d: CGFloat)?
        for (i, w) in words.enumerated() {
            guard let r = w.rect else { continue }
            let dy = max(r.minY - 2 - p.y, 0, p.y - (r.maxY + 2))
            let dx = max(r.minX - p.x, 0, p.x - r.maxX)
            if dy == 0, dx <= 12, dx < (best?.d ?? .infinity) { best = (i, dx) }
        }
        if let b = best { return b.i }
        return axHitWord(p, words: words, pid: pid)
    }

    private static func axHitWord(_ p: CGPoint, words: [SourceWord], pid: pid_t) -> Int? {
        guard words.contains(where: { $0.ax != nil }), AXTextSource.isTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, let el = hit else { return nil }
        let mine = words.indices.filter { words[$0].ax.map { CFEqual($0, el) } ?? false }
        guard !mine.isEmpty else { return nil }
        AXUIElementSetMessagingTimeout(el, 0.25)
        var pt = p, out: CFTypeRef?
        if let v = AXValueCreate(.cgPoint, &pt),
           AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForPositionParameterizedAttribute as CFString, v, &out) == .success,
           let o = out, CFGetTypeID(o) == AXValueGetTypeID() {
            var r = CFRange()
            if AXValueGetValue(o as! AXValue, .cfRange, &r) {
                if let i = mine.last(where: { words[$0].range.location <= r.location }) { return i }
                return mine.first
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
