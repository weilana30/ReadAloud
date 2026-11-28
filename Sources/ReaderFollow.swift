import AppKit

/// Following a manual page change: stop at once, wait for the new page to settle (Kindle animates the turn), capture with retries, read from its top.
extension Reader {
    /// The window changed without our key. Silences and discards everything queued for the old page, then re-reads once the new page holds still.
    /// `captured`: the settled page already read while confirming the move (nothing more to wait for).
    func userMoved(_ t: ReadTarget, captured: (chunk: Chunk, fp: Fingerprint)? = nil) {
        guard !moving else { return }
        moving = true
        appLog("user moved position: restarting from top of visible text" + (captured == nil ? " (after it settles)" : " (page confirmed different)"))
        SelfTest.shared.userMoved()
        gen += 1
        let g = gen, src = lastSource
        fetching = false; advanceOnAppend = false; holding = false; ended = false; lookahead = nil; meta = []
        fs.stop()
        Highlight.shared.clear()
        speaker?.stop()   // immediate: no further old-page sentence can start; also drops speculative / lead audio
        speaker?.statusMessage = "Reading \(t.appName)…"
        Task.detached {
            let r: (chunk: Chunk, fp: Fingerprint)?
            if let captured { r = captured } else { r = await Reader.captureSettled(t, source: src) }
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                self.moving = false
                guard let r else {
                    let why = Reader.fetchIssue
                    self.cancel(); self.fail(why); appLog("read: \(why) (\(t.appName)) after user move")
                    return
                }
                self.begin(r.chunk, fp: r.fp, useSaved: false)
            }
        }
    }

    /// Waits until the window shows three identical fingerprints ~120 ms apart (4 s cap), so a page-turn animation has finished.
    static func settledFingerprint(_ t: ReadTarget, source: String, cap: Double = 4) async -> Fingerprint {
        var prev = await fingerprint(t, source: source), same = 1
        let end = Date().addingTimeInterval(cap)
        while same < 3, Date() < end {
            try? await Task.sleep(nanoseconds: 120_000_000)
            let f = await fingerprint(t, source: source)
            if stable(prev, f) { same += 1 } else { same = 1 }
            prev = f
        }
        return prev
    }

    private static func stable(_ a: Fingerprint, _ b: Fingerprint) -> Bool {
        if let x = a.pixels, let y = b.pixels { return diff(x, y) < 1.5 }
        return !changed(a, b)
    }

    /// Settle, capture, and verify the window did not move during the capture. A blank capture or an OCR result with fewer than ~10 words
    /// is retried (about 2 s); the last non-empty result is accepted. Returns nil (with fetchIssue) when nothing readable turned up.
    static func captureSettled(_ t0: ReadTarget, source: String) async -> (chunk: Chunk, fp: Fingerprint)? {
        let start = Date()
        var best: (chunk: Chunk, fp: Fingerprint)?
        var attempt = 0
        while attempt < 6 {
            attempt += 1
            guard let t = currentWindow(t0) else { fetchIssue = "Window closed"; return nil }
            let fp0 = await settledFingerprint(t, source: attempt == 1 ? source : (best?.chunk.source ?? source))
            if let c = await fetchChunk(t, words: false) {
                let fp1 = await fingerprint(t, source: c.source)
                let words = c.paras.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
                let moved = changed(fp0, fp1) && !stable(fp0, fp1)
                if !moved { best = (c, fp1); if c.source == "ax" || words >= 10 { return best } }
                else { appLog("user move: page still changing during capture (attempt \(attempt)), retrying") }
            } else { appLog("user move: capture attempt \(attempt) failed (\(fetchIssue)), retrying") }
            if Date().timeIntervalSince(start) > 2.5 { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return best
    }
}

// MARK: Confirming a suspected move

extension Reader {
    /// Words (normalised, 4+ letters) of some paragraphs.
    static func wordSet(_ paras: [String]) -> Set<String> {
        var out = Set<String>()
        for p in paras { for w in p.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where w.count >= 4 { out.insert(String(w)) } }
        return out
    }

    /// Is `c` (just captured) still the page whose text is loaded? OCR: >= 70 % of its words are in the loaded page. AX: same first paragraph
    /// at the same position (a different position is a scroll).
    func samePage(_ c: Chunk) -> (same: Bool, why: String) {
        let cur = meta.filter { $0.chunk == onScreenChunk }
        if c.source == "ax" {
            guard let m = cur.first, let p = c.paras.first else { return (false, "no loaded text") }
            let sameText = Reader.norm(p).hasPrefix(String(m.norm.prefix(40))) || m.norm.hasPrefix(String(Reader.norm(p).prefix(40)))
            let f0 = m.frame, f1 = c.frames.first ?? nil
            let samePos = (f0 == nil || f1 == nil) || (abs(f0!.minY - f1!.minY) < 3 && abs(f0!.minX - f1!.minX) < 3)
            return (sameText && samePos, "ax first paragraph \(sameText ? "same" : "different")\(samePos ? "" : ", moved")")
        }
        let a = Reader.wordSet(c.paras), b = Reader.wordSet(cur.map(\.text))
        guard !a.isEmpty, !b.isEmpty else { return (false, "no words") }
        let r = Double(a.intersection(b).count) / Double(a.count)
        return (r >= 0.7, "\(Int(r * 100)) % of the words are on the loaded page")
    }

    /// A page change is suspected (fingerprint differs). Speech keeps going while the page is settled and read again; only a different page
    /// stops it and restarts at its top. The same page (focus / chrome change, window covered and uncovered) just refreshes the fingerprint;
    /// an unreadable window is "unknown" and is looked at again later.
    func confirmMove(_ t: ReadTarget, fp: Fingerprint) {
        guard !moving else { return }
        ticking = true; confirming = true
        let g = gen, src = lastSource, ch = chunkNo
        appLog("page change suspected: checking the page before reacting (speech continues)")
        Task.detached {
            let r = await Reader.captureSettled(t, source: src)
            DispatchQueue.main.async {
                self.ticking = false
                guard g == self.gen else { return }
                self.confirming = false
                let deferred = self.turnDeferred; self.turnDeferred = false
                defer { if deferred, g == self.gen, !self.moving { self.requestTurn("turn requested (was waiting for the page check)") } }
                guard !self.moving, !self.fetching, ch == self.chunkNo else { return }   // a new read overtook the check
                guard let r else { self.suspectBackoff = Date().addingTimeInterval(3); appLog("page check: window not readable right now, ignoring (\(Reader.fetchIssue))"); return }
                let v = self.samePage(r.chunk)
                if v.same { self.lastFP = r.fp; appLog("page check: same page (\(v.why)): not a user move"); return }
                self.userMoved(t, captured: r)
            }
        }
    }
}
