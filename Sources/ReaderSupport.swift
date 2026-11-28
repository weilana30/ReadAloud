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
    static func windowForApp(pid: pid_t, name: String, bundle: String?, titleContains: String? = nil) -> ReadTarget? {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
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
    static var fakeIndex = 1   // the fake window's current page (1-based); our own turn increments it, a READALOUD_FAKE_MANUAL change sets it
    static var fakeBlankLeft = 0
    static var fakePages: Bool { ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] != nil }
    /// Why the last fetchChunk returned nil (a user-facing message); only meaningful right after a nil result.
    static var fetchIssue = "Nothing to read here"
    /// `early` (OCR only) receives the first complete sentences of the page as soon as a fast top-band pass has read them.
    static func fetchChunk(_ t: ReadTarget, early: (([String]) -> Void)? = nil) async -> Chunk? {
        fetchIssue = "Nothing to read here"
        // Test hook: READALOUD_FAKE_PAGES=<dir> serves 1.txt, 2.txt, ... (one per fetch) when real page-turn keys cannot be posted.
        // READALOUD_FAKE_DELAY_MS simulates OCR time per fetch; READALOUD_FAKE_SOURCE=ocr reports the pages as OCR'd (with a top-band early result).
        if let dir = ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] {
            let env = ProcessInfo.processInfo.environment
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
        let ax = ProcessInfo.processInfo.environment["READALOUD_FORCE_OCR"] != nil ? [] : AXTextSource.visibleText(pid: t.pid, windowTitle: t.title, windowFrame: t.frame)   // env: test hook
        if ax.reduce(0, { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }) >= 40 {
            return Chunk(paras: ax.map(\.text), frames: ax.map { $0.frame }, source: "ax", words: AXTextSource.words(of: ax), win: t.frame)
        }
        guard CGPreflightScreenCaptureAccess() else { fetchIssue = "Can't read this window — grant Screen Recording"; return nil }
        do {
            let img = Fast.on ? try await OCRTextSource.captureFast(windowID: t.windowID) : try await OCRTextSource.capture(windowID: t.windowID)
            TL.mark("capture")
            if OCRTextSource.isBlank(img) { fetchIssue = "Capture is blank — this app may block screen capture"; return nil }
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
        } catch { appLog("ocr failed: \(error.localizedDescription)"); return nil }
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
        var px = [UInt8](repeating: 0, count: 1024)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: 32, height: 32)); return true
        }
        return ok ? px : nil
    }

    static func fingerprint(_ t: ReadTarget, source: String) async -> Fingerprint {
        if fakePages { return Fingerprint(pixels: nil, text: "fake\(fakeIndex)") }   // test hook: the real window never changes, and must not look like the user moving
        if source == "ax" {
            let c = AXTextSource.visibleText(pid: t.pid, windowTitle: t.title, windowFrame: t.frame).first
            return Fingerprint(pixels: nil, text: c.map { "\($0.text.prefix(200))|\(Int($0.frame.minX)),\(Int($0.frame.minY))" } ?? "")
        }
        return Fingerprint(pixels: await thumb(t.windowID), text: nil)
    }

    /// Fingerprint of an already fetched AX chunk (same format as fingerprint(), without walking the tree again).
    static func axFingerprint(_ c: Chunk) -> Fingerprint {
        if fakePages { return Fingerprint(pixels: nil, text: "fake\(fakeIndex)") }
        return Fingerprint(pixels: nil, text: c.paras.first.map { "\($0.prefix(200))|\(Int(c.frames.first??.minX ?? 0)),\(Int(c.frames.first??.minY ?? 0))" } ?? "")
    }

    static func diff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
    }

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
