import AppKit

/// Following a manual page change: stop at once, wait for the new page to settle (Kindle animates the turn), capture with retries, read from its top.
extension Reader {
    /// The window changed without our key. Silences and discards everything queued for the old page, then re-reads once the new page holds still.
    func userMoved(_ t: ReadTarget) {
        guard !moving else { return }
        moving = true
        appLog("user moved position: restarting from top of visible text (after it settles)")
        SelfTest.shared.userMoved()
        gen += 1
        let g = gen, src = lastSource
        fetching = false; advanceOnAppend = false; holding = false; ended = false; lookahead = nil; meta = []
        fs.stop()
        Highlight.shared.clear()
        speaker?.stop()   // immediate: no further old-page sentence can start; also drops speculative / lead audio
        speaker?.statusMessage = "Reading \(t.appName)…"
        Task.detached {
            let r = await Reader.captureSettled(t, source: src)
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
            if let c = await fetchChunk(t) {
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
