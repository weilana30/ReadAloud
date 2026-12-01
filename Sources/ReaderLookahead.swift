import AppKit

/// AX look-ahead: while a page is being read, the text just below the visible area is read from the AX tree (before any scrolling)
/// so its first sentences can be synthesized in the background. After the page turn the visible text is compared with it.
extension Reader {
    /// Paragraphs of the next screenful, or nil when there is nothing usable (not an AX source, too little text).
    static func peekNext(_ t: ReadTarget) -> [String]? {
        if let dir = ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] {
            guard let txt = try? String(contentsOfFile: "\(dir)/\(min(fakeIndex + 1, 99)).txt") else { return nil }
            return txt.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        }
        if PDFText.active, PDFText.isCandidate(t) { return PDFText.peekNext(t) }
        let ax = AXTextSource.textBelowVisible(pid: t.pid, windowTitle: t.title, windowFrame: t.frame)
        guard ax.reduce(0, { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }) >= 15 else { return nil }
        return ax.map(\.text)
    }

    func scheduleLookahead() {
        lookahead = nil
        guard Fast.on, !followMode, lastSource == "ax", let t0 = target, autoTurnPages || !isBookLike else { return }
        let g = gen, ch = chunkNo
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
            guard let t = Reader.currentWindow(t0) else { return }
            let t1 = Date(), paras = Reader.peekNext(t)
            DispatchQueue.main.async {
                guard g == self.gen, ch == self.chunkNo, !self.fetching else { return }
                guard let paras, !paras.isEmpty else { appLog("ax look-ahead: nothing below the visible area (chunk \(ch))"); return }
                let sents = paras.flatMap { Speaker.split($0) }
                self.lookahead = (ch, sents.prefix(8).map(Reader.norm))
                self.speaker?.speculate(Array(sents.prefix(2)), urgent: false)
                appLog("ax look-ahead: chunk \(ch + 1) text read before scrolling in \(Int(Date().timeIntervalSince(t1) * 1000)) ms, \(sents.count) sentences; first: \(sents.first?.prefix(50) ?? "")")
            }
        }
    }

    /// Called with the new page's queued items (chunkNo already advanced): do the first ones match what was read before scrolling?
    func verifyLookahead(_ items: [QItem]) {
        defer { lookahead = nil }
        guard let la = lookahead, la.chunk == chunkNo - 1 else { return }
        let n = items.map { Reader.norm($0.text) }
        // The first pre-read sentence should be the first (or nearly first) new item; count how many in a row match from there.
        var m = 0
        if let p = n.prefix(3).firstIndex(of: la.norms[0]) { while p + m < n.count, m < la.norms.count, n[p + m] == la.norms[m] { m += 1 } }
        let hit = m > 0
        appLog("ax look-ahead verify: \(m) leading sentence(s) match the pre-scroll text -> \(hit ? "HIT (audio pre-synthesized)" : "MISS (fell back to normal path)")")
        TL.note("lookahead=\(hit ? "hit" : "miss")")
    }
}
