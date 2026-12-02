import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Stateless helpers for Reader: window lookup, text fetch, fingerprints, page-turn key events.
extension Reader {
    static func windowInfo(_ d: [String: Any]) -> (id: CGWindowID, pid: pid_t, title: String?, frame: CGRect)? {
        guard let id = d[kCGWindowNumber as String] as? CGWindowID, let pid = d[kCGWindowOwnerPID as String] as? pid_t,
              let b = d[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        let f = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        return (id, pid, d[kCGWindowName as String] as? String, f)
    }

    /// Largest normal on-screen window of the app.
    static func windowForApp(pid: pid_t, name: String, bundle: String?, titleContains: String? = nil, anySpace: Bool = false) -> ReadTarget? {
        let list = (CGWindowListCopyWindowInfo([anySpace ? .optionAll : .optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let ws = list.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }.compactMap(windowInfo).filter { $0.pid == pid && $0.frame.width > 100 && (titleContains == nil || ($0.title ?? "").contains(titleContains!)) }
        guard let w = ws.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return nil }
        return ReadTarget(pid: pid, appName: name, bundleID: bundle, title: w.title, windowID: w.id, frame: w.frame)
    }

    /// Refreshes title/frame; nil if the window no longer exists.
    static func currentWindow(_ t: ReadTarget) -> ReadTarget? {
        if t.windowID == 0, ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] != nil { return t }   // --selftest-pages: no window
        let list = (CGWindowListCopyWindowInfo([.optionIncludingWindow], t.windowID) as? [[String: Any]]) ?? []
        guard let w = list.compactMap(windowInfo).first else { return nil }
        var n = t; n.frame = w.frame; if let ti = w.title, !ti.isEmpty { n.title = ti }
        return n
    }

    /// AX first; if it yields fewer than ~40 words, OCR the window.
    static var followWeb: AXUIElement?   // set while a scrolling web page is being followed (its position is the fingerprint)
    static var fakeIndex = 1   // the fake window's current page (1-based); our own turn increments it, a READALOUD_FAKE_MANUAL change sets it
    static var fakeBlankLeft = 0
    static var fakeDown = false   // READALOUD_FAKE_UNCAPTURABLE="start@seconds": the fake window cannot be captured for a while (set by SelfTest)
    /// True when the last fetchChunk failure was about capturing the window (blank / not capturable), not about its content: worth retrying.
    static var fetchTransient = false
    static var fakePages: Bool { ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] != nil }
    /// Why the last fetchChunk returned nil (a user-facing message); only meaningful right after a nil result.
    static var fetchIssue = "Nothing to read here"
    /// `early` (OCR only) receives the first complete sentences of the page as soon as a fast top-band pass has read them.
    static func fetchChunk(_ t: ReadTarget, early: (([String]) -> Void)? = nil, followAfter: (norm: String, index: Int)? = nil, words wantWords: Bool = true) async -> Chunk? {
        fetchIssue = "Nothing to read here"; fetchTransient = false
        // Test hook: READALOUD_FAKE_PAGES=<dir> serves 1.txt, 2.txt, ... (one per fetch) when real page-turn keys cannot be posted.
        // READALOUD_FAKE_DELAY_MS simulates OCR time per fetch; READALOUD_FAKE_SOURCE=ocr reports the pages as OCR'd (with a top-band early result).
        if let dir = ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] {
            let env = ProcessInfo.processInfo.environment
            if fakeDown { fetchIssue = "Capture is blank — this app may block screen capture"; fetchTransient = true; return nil }
            if fakeBlankLeft > 0 {   // READALOUD_FAKE_BLANK=<n>: the first n fetches after a manual move come back blank (retry test)
                fakeBlankLeft -= 1; fetchIssue = "Capture is blank — this app may block screen capture"; return nil
            }
            let txt = (try? String(contentsOfFile: "\(dir)/\(min(fakeIndex, 99)).txt")) ?? (try? String(contentsOfFile: "\(dir)/last.txt")) ?? ""
            let paras = txt.components(separatedBy: "\n\n").filter { !$0.isEmpty }
            let ms = Double(env["READALOUD_FAKE_DELAY_MS"] ?? "") ?? 0, ocr = env["READALOUD_FAKE_SOURCE"] == "ocr"
            if ms > 0 {
                if ocr, let early, let p = paras.first {
                    try? await Task.sleep(nanoseconds: UInt64(ms * 0.3 * 1e6)); early(Array(Speaker.split(p).prefix(2)))
                    try? await Task.sleep(nanoseconds: UInt64(ms * 0.7 * 1e6))
                } else { try? await Task.sleep(nanoseconds: UInt64(ms * 1e6)) }
            }
            TL.mark("capture")
            return paras.isEmpty ? nil : Chunk(paras: paras, frames: paras.map { _ in nil }, source: ocr ? "ocr" : "ax")
        }
        // Preview showing a PDF file: read the file itself (cleaned of headers, footnotes, references...) instead of the screen.
        if ProcessInfo.processInfo.environment["READALOUD_FORCE_OCR"] == nil, PDFText.isCandidate(t) {
            switch PDFText.chunk(t) {
            case .chunk(var c): PreviewScroll.makeFollowing(&c, t); return c
            case .empty(let why): fetchIssue = why; return nil
            case .unavailable: break
            }
        }
        if ProcessInfo.processInfo.environment["READALOUD_FORCE_OCR"] == nil {
            switch await webChunk(t, after: followAfter) {
            case .chunk(let c): return c
            case .failed: return nil
            case .notWeb: break
            }
        }
        // Books (Kindle): exact text from Accessibility; word boxes from OCR (awaited here only when the caller needs them right now).
        if ProcessInfo.processInfo.environment["READALOUD_FORCE_OCR"] == nil, let snap = bookSnapshot(t) {
            bookRaw = snap.raw
            var c = bookChunk(snap.raw, t)
            if wantWords, CGPreflightScreenCaptureAccess(),
               let w = await ocrBookWords(t, raw: snap.raw, tries: 3, delay: 200_000_000, alive: { true }, early: nil) { c.words = w }
            return c
        }
        resetBook()
        let ax = ProcessInfo.processInfo.environment["READALOUD_FORCE_OCR"] != nil ? [] : AXTextSource.visibleText(pid: t.pid, windowTitle: t.title, windowFrame: t.frame)   // env: test hook
        if ax.reduce(0, { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }) >= 40 {
            return Chunk(paras: ax.map(\.text), frames: ax.map { $0.frame }, source: "ax", words: AXTextSource.words(of: ax), win: t.frame)
        }
        guard CGPreflightScreenCaptureAccess() else { fetchIssue = "Can't read this window — grant Screen Recording"; return nil }
        do {
            let img = Fast.on ? try await OCRTextSource.captureFast(windowID: t.windowID) : try await OCRTextSource.capture(windowID: t.windowID)
            TL.mark("capture")
            if OCRTextSource.isBlank(img) { fetchIssue = "Capture is blank — this app may block screen capture"; fetchTransient = true; return nil }
            // Fast pass over the top band of the page runs in parallel with the full-page OCR; the caller starts synthesizing from it.
            let top = TopBox()
            if let early {
                Task.detached {
                    guard let lines = try? OCRTextSource.recognizeTop(img) else { return }
                    let s = OCRTextSource.earlySentences(lines)
                    top.set(s); TL.mark("top")
                    if !s.isEmpty { early(s) }
                }
            }
            // With a top-band pass running, the full page goes to a low-priority thread: Kokoro's first piece is the critical path.
            let lines = early != nil && Fast.on ? try await Task.detached(priority: .utility) { try OCRTextSource.recognize(img) }.value : try OCRTextSource.recognize(img)
            let ps = OCRTextSource.clean(lines)
            guard !ps.isEmpty else { return nil }
            if early != nil, let first = top.get().first {
                let ok = Reader.norm(ps.map(\.text).joined()).hasPrefix(Reader.norm(first))
                TL.note("topband=\(ok ? "match" : "MISMATCH")")
            }
            let f = t.frame
            return Chunk(paras: ps.map(\.text), frames: ps.map { p in
                CGRect(x: f.minX + p.boundingBox.minX * f.width, y: f.minY + p.boundingBox.minY * f.height,
                       width: p.boundingBox.width * f.width, height: p.boundingBox.height * f.height)
            }, source: "ocr", words: ps.flatMap { $0.words }.compactMap { w in
                let n = WordMapper.norm(w.text)
                guard !n.isEmpty else { return nil }
                return SourceWord(norm: n, rect: CGRect(x: f.minX + w.box.minX * f.width, y: f.minY + w.box.minY * f.height,
                                                        width: w.box.width * f.width, height: w.box.height * f.height))
            }, win: t.frame)
        } catch { appLog("ocr failed: \(error.localizedDescription)"); fetchTransient = true; return nil }
    }

    /// Thread-safe holder for the top-band result (written by the parallel pass, read when the full OCR finishes).
    final class TopBox {
        private let l = NSLock(); private var v: [String] = []
        func set(_ s: [String]) { l.lock(); v = s; l.unlock() }
        func get() -> [String] { l.lock(); defer { l.unlock() }; return v }
    }

    static func axSelection(pid: pid_t) -> String? {
        guard AXTextSource.isTrusted(prompt: false) else { return nil }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.3)
        var f: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f,
              AXUIElementCopyAttributeValue(f as! AXUIElement, kAXSelectedTextAttribute as CFString, &s) == .success,
              let str = (s as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else { return nil }
        return str
    }

    // MARK: Fingerprints

    /// 32x32 grayscale thumbnail of the window.
    static func thumb(_ windowID: CGWindowID) async -> [UInt8]? {
        if Fast.on, let fast = await OCRTextSource.thumbFast(windowID: windowID) { return fast }
        guard let img = try? await OCRTextSource.capture(windowID: windowID) else { return nil }
        return OCRTextSource.isBlank(img) ? nil : contentThumb(img)
    }

    /// Share of the window height ignored at the top (title bar, toolbar) and bottom (status / progress bar) when fingerprinting:
    /// those bands change with focus (active / inactive dimming) without the page changing.
    static let chromeTop = 0.10, chromeBottom = 0.08

    /// 32x32 grayscale of the page CONTENT region of a window image (top and bottom chrome cropped away).
    static func contentThumb(_ img: CGImage) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: 1024)
        let keep = 1 - chromeTop - chromeBottom, h = 32 / keep
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            // Origin is bottom-left: the image's top `chromeTop` share ends up above the context, its bottom `chromeBottom` share below it.
            ctx.draw(img, in: CGRect(x: 0, y: -chromeBottom * h, width: 32, height: h)); return true
        }
        return ok ? px : nil
    }

    static func fingerprint(_ t: ReadTarget, source: String) async -> Fingerprint {
        if fakePages {   // test hook: the real window never changes, and must not look like the user moving
            if fakeDown { return Fingerprint(pixels: nil, text: nil) }   // READALOUD_FAKE_UNCAPTURABLE: nothing can be captured right now
            // READALOUD_FAKE_NOISE=<seconds>: the "window" looks different every few seconds (focus / chrome change) though the page is the same.
            let period = Double(ProcessInfo.processInfo.environment["READALOUD_FAKE_NOISE"] ?? "") ?? 0
            return Fingerprint(pixels: nil, text: "fake\(fakeIndex)" + (period > 0 ? "~\(Int(Date().timeIntervalSince1970 / period))" : ""))
        }
        if source == "ax", let f = PDFText.fingerprint(t) { return f }   // Preview PDF read from its file
        if source == "ax", let w = followWeb {   // scrolling web page: the page's top edge is the position
            return Fingerprint(pixels: nil, text: AXWebContent.webY(w).map { "web\(Int($0))" } ?? "")
        }
        if source == "axbook" {
            if let el = bookEl, let s = AXTextSource.stringValue(el) { return bookFingerprint(s) }
            return Fingerprint(pixels: nil, text: bookSnapshot(t).map { bookFingerprint($0.raw).text } ?? nil)
        }
        if source == "ax" {
            let c = AXTextSource.visibleText(pid: t.pid, windowTitle: t.title, windowFrame: t.frame).first
            return Fingerprint(pixels: nil, text: c.map { "\($0.text.prefix(200))|\(Int($0.frame.minX)),\(Int($0.frame.minY))" } ?? "")
        }
        return Fingerprint(pixels: await thumb(t.windowID), text: nil)
    }

    /// Fingerprint of an already fetched AX chunk (same format as fingerprint(), without walking the tree again).
    static func axFingerprint(_ c: Chunk) -> Fingerprint {
        if let tag = c.tag { return Fingerprint(pixels: nil, text: tag) }
        if let raw = c.raw { return bookFingerprint(raw) }
        if let w = c.follow?.web { return Fingerprint(pixels: nil, text: AXWebContent.webY(w).map { "web\($0 == 0 ? 0 : Int($0))" } ?? "") }
        if fakePages { return Fingerprint(pixels: nil, text: "fake\(fakeIndex)") }
        return Fingerprint(pixels: nil, text: c.paras.first.map { "\($0.prefix(200))|\(Int(c.frames.first??.minX ?? 0)),\(Int(c.frames.first??.minY ?? 0))" } ?? "")
    }

    static func diff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
    }

    /// A fingerprint that carries no information (capture failed / AX unreadable): "unknown", never "changed".
    static func isUnknown(_ f: Fingerprint) -> Bool { f.pixels == nil && (f.text ?? "").isEmpty }

    static func changed(_ a: Fingerprint, _ b: Fingerprint) -> Bool {
        if let x = a.pixels, let y = b.pixels { return diff(x, y) > 6 }
        if let x = a.text, let y = b.text { return x != y }
        return false
    }

    // MARK: Page turning

    static func pageKey(_ t: ReadTarget) -> CGKeyCode { bookIDs.contains(t.bundleID ?? "") ? 124 : 121 }

    private static var askedPostEvent = false
    /// Page turns need post-event access. Prompts once (AX trust + post-event) and returns false when missing.
    static func ensurePostEvent() -> Bool {
        if CGPreflightPostEventAccess() { return true }
        if !askedPostEvent {
            askedPostEvent = true
            _ = CGRequestPostEventAccess()
            _ = AXTextSource.isTrusted(prompt: true)
        }
        return false
    }

    static func postKey(_ key: CGKeyCode, pid: pid_t) {
        let src = CGEventSource(stateID: .combinedSessionState)
        CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)?.postToPid(pid)
        CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)?.postToPid(pid)
    }

    /// Polls a tiny fingerprint every ~50 ms until the image changed and then held still for one more poll (page animation done).
    private static func waitForChange(_ t: ReadTarget, from before: [UInt8]?, timeout: Double) async -> (ok: Bool, settled: [UInt8]?) {
        let end = Date().addingTimeInterval(timeout)
        var changed: [UInt8]?
        while Date() < end {
            try? await Task.sleep(nanoseconds: Fast.on ? 50_000_000 : 150_000_000)
            guard let now = await thumb(t.windowID), let before else { continue }
            if let prev = changed {
                if !Fast.on || diff(prev, now) < 1.5 { TL.mark("changed"); return (true, now) }
                changed = now
            } else if diff(before, now) > 3 { changed = now }
        }
        return (changed != nil, nil)
    }

    /// Turns the page of an OCR'd window and waits for the image to change; returns which path worked.
    static func turnOCRPage(_ t: ReadTarget, before known: [UInt8]? = nil) async -> (path: String, settled: [UInt8]?) {
        var before = known
        if before == nil { before = await thumb(t.windowID) }
        let key = pageKey(t)
        postKey(key, pid: t.pid); TL.mark("key")
        let w1 = await waitForChange(t, from: before, timeout: 2.5)
        if w1.ok { appLog("page turn: background key worked"); return ("bg-key", w1.settled) }
        if await thumb(t.windowID) == nil { appLog("page turn: key posted but the window cannot be captured right now (covered / other Space / minimized)"); return ("uncapturable", nil) }
        let prev = NSWorkspace.shared.frontmostApplication
        let app = NSRunningApplication(processIdentifier: t.pid)
        app?.activate(options: [])
        try? await Task.sleep(nanoseconds: 400_000_000)
        postKey(key, pid: t.pid)
        let w2 = await waitForChange(t, from: before, timeout: 2.5), ok = w2.ok
        if let prev, prev.processIdentifier != t.pid { prev.activate(options: []) }
        appLog("page turn: background key ignored; activate fallback \(ok ? "worked" : "also failed (end of document?)")")
        return (ok ? "activate" : "no-change", w2.settled)
    }
}

// MARK: Web pages (browsers)

extension Reader {
    enum WebFetch { case chunk(Chunk), failed, notWeb }
    /// Words fetched per chunk in follow-along mode (the next chunk is fetched when the reader gets within two paragraphs of the end).
    static let followChunkWords = 700

    /// Page text for a browser window: content only (see AXWebContent). `after` continues behind the paragraph a previous chunk ended with.
    static func webChunk(_ t: ReadTarget, after: (norm: String, index: Int)?) async -> WebFetch {
        let bid = NSRunningApplication(processIdentifier: t.pid)?.bundleIdentifier ?? ""
        var page = AXTextSource.webPage(pid: t.pid, windowTitle: t.title, windowFrame: t.frame)
        if page == nil, AXAccess.needsEnable(pid: t.pid) {   // Gecko, Chromium, Electron: the AX tree exists only when asked for (restored when reading stops)
            let gecko = AXAccess.kind(pid: t.pid) == .gecko
            AXAccess.enable(pid: t.pid)
            for _ in 0..<10 where page == nil { try? await Task.sleep(nanoseconds: gecko ? 300_000_000 : 350_000_000); page = AXTextSource.webPage(pid: t.pid, windowTitle: t.title, windowFrame: t.frame) }
            if page == nil, !gecko {   // second attempt: AXEnhancedUserInterface as well
                AXAccess.enable(pid: t.pid, eui: true)
                for _ in 0..<8 where page == nil { try? await Task.sleep(nanoseconds: 350_000_000); page = AXTextSource.webPage(pid: t.pid, windowTitle: t.title, windowFrame: t.frame) }
            }
        }
        if page == nil, !bookIDs.contains(bid) { page = PreviewScroll.page(pid: t.pid, windowTitle: t.title, windowFrame: t.frame) }   // PDF in Preview: scrolling document
        guard let page else {
            let app = AXUIElementCreateApplication(t.pid)
            let wins = (AXTextSource.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            appLog("web: no web area for \(t.appName) '\(t.title ?? "")' (AX windows: \(wins.map { AXTextSource.attr($0, kAXTitleAttribute) as? String ?? "?" }), trusted \(AXTextSource.isTrusted(prompt: false)))")
            return .notWeb
        }
        let paras = page.paras, vp = page.viewport
        let total = paras.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        guard total >= 5 else { fetchIssue = "No readable text on this page"; return .failed }
        let autoTurn = (UserDefaults.standard.object(forKey: autoTurnKey) as? Bool) ?? true
        var start: Int
        if let a = after {
            let hits = paras.indices.filter { norm(paras[$0].text) == a.norm }
            guard let h = hits.min(by: { abs($0 - a.index) < abs($1 - a.index) }) else { appLog("web: lost my place (last paragraph read is gone from the page)"); fetchIssue = "Lost my place on the page"; return .failed }
            start = h + 1
        } else { start = AXWebContent.firstVisible(paras, viewport: vp) }
        guard start < paras.count else { fetchIssue = page.stoppedAtReferences ? "End of article" : "End of page"; return .failed }
        var take: [AXChunk] = [], words = 0
        for p in paras[start...] {
            if after == nil, !autoTurn, !take.isEmpty, p.frame.minY >= vp.maxY { break }   // auto-turn off: the visible text only
            take.append(p); words += p.text.split(whereSeparator: \.isWhitespace).count
            if (autoTurn || after != nil), words >= followChunkWords { break }
        }
        let last = take.last.map { (norm: norm($0.text), index: start + take.count - 1) }
        return .chunk(Chunk(paras: take.map(\.text), frames: take.map { $0.frame }, source: "ax", words: AXTextSource.words(of: take), win: t.frame,
                            follow: FollowInfo(web: page.web, viewport: vp, last: last, clip: page.clip)))
    }
}
