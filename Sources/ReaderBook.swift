import AppKit
import ApplicationServices

/// Kindle (and other "one big AX text element" book apps): the spoken text comes from Accessibility, exactly and in reading order;
/// OCR runs in the background only to find word boxes for the highlight and never delays speech.
extension Reader {
    static let bookApps: Set<String> = ["com.amazon.Lassen"]
    /// The AX element holding the visible text of the book window being read, and its value for the page currently loaded.
    static var bookEl: AXUIElement?
    static var bookRaw: String?
    static func resetBook() { bookEl = nil; bookRaw = nil }

    static func wordCount(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }

    /// Current AX text of a book window. `minWords` is 40 when deciding whether AX is usable at all, 1 once the book is being read through AX
    /// (a short last page must not look like "no text").
    static func bookSnapshot(_ t: ReadTarget) -> (el: AXUIElement, raw: String)? {
        guard bookApps.contains(t.bundleID ?? ""), !fakePages else { return nil }
        let minWords = bookEl == nil ? 40 : 1
        if let el = bookEl, let s = AXTextSource.stringValue(el), wordCount(s) >= minWords { return (el, s) }
        bookEl = nil
        guard let r = AXTextSource.largestValueElement(pid: t.pid, windowTitle: t.title, windowFrame: t.frame), wordCount(r.text) >= minWords else { return nil }
        bookEl = r.el
        return (r.el, r.text)
    }

    /// Cheap text fingerprint of a page (same format whether computed from a chunk or from a fresh AX read).
    static func bookFingerprint(_ raw: String) -> Fingerprint {
        Fingerprint(pixels: nil, text: "kb\(raw.utf16.count)|\(raw.prefix(120))|\(raw.suffix(60))")
    }

    static func bookChunk(_ raw: String, _ t: ReadTarget) -> Chunk {
        let paras = BookText.paragraphs(raw)
        return Chunk(paras: paras, frames: paras.map { _ in nil }, source: "axbook", words: [], win: t.frame, raw: raw)
    }

    // MARK: Word boxes from OCR (background)

    static func sourceWords(_ ps: [OCRParagraph], frame f: CGRect) -> [SourceWord] {
        ps.flatMap { $0.words }.compactMap { w in
            let n = WordMapper.norm(w.text)
            guard !n.isEmpty else { return nil }
            return SourceWord(norm: n, rect: CGRect(x: f.minX + w.box.minX * f.width, y: f.minY + w.box.minY * f.height,
                                                    width: w.box.width * f.width, height: w.box.height * f.height))
        }
    }

    /// Share of the OCR words (3+ letters) that occur in the AX text: low while the page is still animating or when the capture shows another page.
    static func coverage(_ ws: [SourceWord], known: Set<String>) -> Double {
        let long = ws.filter { $0.norm.count >= 3 }
        guard !long.isEmpty else { return 0 }
        return Double(long.filter { known.contains($0.norm) }.count) / Double(long.count)
    }

    /// Captures the window and OCRs it until the result matches `raw` (the AX text of the page that should be on screen).
    /// `early` gets the top-band words as soon as they are read; the full-page words are returned.
    static func ocrBookWords(_ t: ReadTarget, raw: String, tries: Int, delay: UInt64, alive: () -> Bool, early: (([SourceWord]) -> Void)?) async -> [SourceWord]? {
        let known = Set(BookText.tokens(raw))
        for attempt in 1...tries {
            guard alive() else { return nil }
            if attempt > 1 { try? await Task.sleep(nanoseconds: delay) }
            guard let img = try? await OCRTextSource.captureFast(windowID: t.windowID), !OCRTextSource.isBlank(img) else { continue }
            if let early, let lines = try? OCRTextSource.recognizeTop(img) {
                let band = sourceWords(OCRTextSource.clean(lines), frame: t.frame)
                if band.count >= 8 {
                    if coverage(band, known: known) < 0.6 { continue }   // old page or a frame of the turn animation
                    early(band)
                }
            }
            guard alive() else { return nil }
            let lines = await Task.detached(priority: .utility) { try? OCRTextSource.recognize(img) }.value
            guard let lines else { continue }
            let words = sourceWords(OCRTextSource.clean(lines), frame: t.frame)
            if words.count >= 10, coverage(words, known: known) >= 0.6 { return words }
        }
        return nil
    }

    /// After a book page is queued: find its word boxes in the background and hand them to the highlight.
    func loadBookWords(chunk ch: Int, raw: String) {
        guard let t0 = target else { return }
        let g = gen, t1 = Date()
        Task.detached(priority: .userInitiated) {
            guard let t = Reader.currentWindow(t0) else { return }
            let alive: () -> Bool = { DispatchQueue.main.sync { g == self.gen && self.chunkNo == ch } }
            let early: ([SourceWord]) -> Void = { w in
                DispatchQueue.main.async { if g == self.gen, self.chunkNo == ch { self.applyBookWords(ch, w, t.frame, tag: "top band", since: t1) } }
            }
            // Retry for a while: the window may be covered / on another Space right now.
            let w = await Reader.ocrBookWords(t, raw: raw, tries: 25, delay: 250_000_000, alive: alive, early: early)
            DispatchQueue.main.async {
                guard g == self.gen, self.chunkNo == ch else { return }
                if let w { self.applyBookWords(ch, w, t.frame, tag: "full page", since: t1) }
                else { appLog("book words: no usable OCR for chunk \(ch) (highlight off for this page)") }
            }
        }
    }

    func applyBookWords(_ ch: Int, _ w: [SourceWord], _ win: CGRect, tag: String, since: Date) {
        let idxs = meta.indices.filter { meta[$0].chunk == ch }
        guard !idxs.isEmpty else { return }
        // The sentences were queued before any word list existed (wordStart 0): align them now, in reading order, so a sentence or
        // phrase that also occurs earlier on the page is matched at its own position.
        let starts = Reader.sentenceStarts(idxs.map { meta[$0].text }, words: w, lead: chunkLead[ch] ?? [])
        for (n, i) in idxs.enumerated() { meta[i].words = w; meta[i].win = win; meta[i].wordStart = starts[n] }
        appLog("book words: chunk \(ch) \(tag) (\(w.count) words) \(Int(Date().timeIntervalSince(since) * 1000)) ms after the text was queued; sentence word starts \(starts.prefix(12))")
        if let k = lastStarted, k < meta.count, meta[k].chunk == ch, ch == onScreenChunk, !fetching, let t = target {
            Highlight.shared.begin(id: k, sentence: meta[k].text, words: w, win: win, windowID: t.windowID, frame: meta[k].frame, clip: nil, wordStart: meta[k].wordStart)
        }
    }

    /// Texts of the sentences queued before `i` from the same chunk (the highlight maps a sentence to the first match AFTER them).
    func priorTexts(_ i: Int) -> [String] {
        guard i < meta.count else { return [] }
        let ch = meta[i].chunk
        return meta[..<i].filter { $0.chunk == ch }.map(\.text)
    }

    /// Called by the highlight when a sentence's word map is ready.
    func highlightMapped(id: Int, exact: Int, total: Int) {
        guard id < meta.count else { return }
        let ch = meta[id].chunk
        if exact > 0, hlLagChunk == ch, let t0 = hlLagStart {
            appLog("HL-LAG chunk \(ch): first correct highlight \(Int(Date().timeIntervalSince(t0) * 1000)) ms after the page's first spoken sentence started (sentence #\(id), \(exact)/\(total) words)")
            hlLagChunk = -1
        }
    }

    // MARK: Page turn through Accessibility

    /// Polls the AX value every ~30 ms; true as soon as it differs from `old`.
    static func pollBook(_ t: ReadTarget, old: String?, secs: Double) async -> Bool {
        let end = Date().addingTimeInterval(secs)
        var nils = 0
        repeat {
            if let el = bookEl, let v = AXTextSource.stringValue(el) {
                nils = 0
                if v != old, v.contains(where: { !$0.isWhitespace }) { bookRaw = v; return true }
            } else {
                nils += 1
                if nils >= 3 { bookEl = nil; _ = bookSnapshot(t) }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        } while Date() < end
        return false
    }

    /// Posts the page-turn key and waits for the AX text to change. Falls back to the screen-based turn (activate the app) when the key is
    /// ignored; holds while the window cannot be captured. Returns the path taken ("no-change" = the key did nothing, e.g. end of book).
    func turnBook(_ t0: ReadTarget, old: String?, g: Int) async -> String {
        let t = t0
        Reader.postKey(Reader.pageKey(t), pid: t.pid); TL.mark("key")
        if await Reader.pollBook(t, old: old, secs: 2.5) { TL.mark("changed"); return "ax-poll" }
        var waited = false
        defer { if waited { DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = nil } } } }
        while true {
            let alive = DispatchQueue.main.sync { g == self.gen }
            guard alive, let t2 = Reader.currentWindow(t0) else { return "no-change" }
            if let px = await Reader.thumb(t2.windowID) {
                let r = await Reader.turnOCRPage(t2, before: px)   // posts the key again (background, then with the app activated)
                if await Reader.pollBook(t2, old: old, secs: 1.0) { TL.mark("changed"); return "ax-poll(\(r.path))" }
                return "no-change"
            }
            if !waited { waited = true; appLog("page turn: key posted but the window cannot be captured right now (covered / other Space / minimized)"); DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = "Window not visible — waiting" } } }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if await Reader.pollBook(t2, old: old, secs: 0.05) { TL.mark("changed"); appLog("page turn: window capturable again / page changed"); return "ax-poll(late)" }
        }
    }
}

// MARK: Text -> paragraphs

enum BookText {
    /// Normalised word tokens (letters and digits only, 3+ chars) of a page.
    static func tokens(_ raw: String) -> [String] {
        WordMapper.tokenize(raw).map(\.norm).filter { $0.count >= 3 }
    }

    /// Kindle's AX value is one run of text: lines end with a double space, and a paragraph's last line is joined to the next paragraph's
    /// first line by a single space. Lines that are much longer than the typical one therefore hold a paragraph break, which is placed at
    /// the sentence end that leaves a plausible line on each side. Double spaces are collapsed.
    static func paragraphs(_ raw: String) -> [String] {
        let flat = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        let segs = flat.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !segs.isEmpty else { return [] }
        let lens = segs.map(\.count).sorted()
        let m = max(20, lens[min(lens.count - 1, lens.count * 6 / 10)])
        var paras: [String] = [], cur: [String] = []
        for s in segs {
            let parts = split(s, line: m)
            cur.append(parts[0])
            for p in parts.dropFirst() { paras.append(cur.joined(separator: " ")); cur = [p] }
        }
        if !cur.isEmpty { paras.append(cur.joined(separator: " ")) }
        return paras
    }

    private static let ends = Set(".!?\u{201D}\u{2019}\")")
    private static let starts = Set("\u{201C}\u{2018}\"'(")

    private static func split(_ s: String, line m: Int) -> [String] {
        guard Double(s.count) > 1.4 * Double(m) else { return [s] }
        let ch = Array(s)
        var best: (i: Int, score: Double)?
        for i in 1..<max(1, ch.count - 1) where ch[i] == " " && ends.contains(ch[i - 1]) && (ch[i + 1].isUppercase || starts.contains(ch[i + 1]) || ch[i + 1].isNumber) {
            let l = i, r = ch.count - i - 1
            let over = Double(max(0, max(l, r) - Int(1.15 * Double(m))))
            let score = over * 10 + abs(Double(r) - Double(m))   // the right part is the paragraph's first line: about a full line
            if best == nil || score < best!.score { best = (i, score) }
        }
        guard let b = best else { return [s] }
        return [String(ch[..<b.i])] + split(String(ch[(b.i + 1)...]), line: m)
    }
}
