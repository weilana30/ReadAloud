import AppKit
import ApplicationServices

struct ReadTarget {
    let pid: pid_t
    let appName: String
    let bundleID: String?
    var title: String?
    let windowID: CGWindowID
    var frame: CGRect
}

/// Per-queued-sentence bookkeeping; `frame` (global screen coords) is kept for the later highlight overlay.
struct ChunkMeta {
    let norm: String; let source: String; let chunk: Int; let frame: CGRect?; var words: [SourceWord] = []; var win: CGRect = .zero
    var text = ""
    var partial = false          // trailing unterminated sentence of a page (its remainder is on the next page)
    var lastLoc: Int?            // UTF-16 offset of the final word inside `text`
    var lastWord = ""
    var para = 0                 // paragraph number (queue-wide), for fetching ahead
    var wordStart = 0            // index in `words` where this sentence begins (sequential alignment; disambiguates repeats)
    var anchor: ScrollTracker.Sample?   // see Chunk.anchor
    var clip: CGRect?            // visible part of a scrolling page (highlight is drawn inside it only)
}
typealias QItem = (text: String, para: Int, frame: CGRect?, partial: Bool)

/// `words`/`win`: on-screen word boxes (or AX elements) and the window frame they were captured in, for word highlighting.
struct Chunk { var paras: [String]; var frames: [CGRect?]; var source: String; var words: [SourceWord] = []; var win: CGRect = .zero; var follow: FollowInfo?; var raw: String? = nil; var tag: String? = nil; var pdfEnd: [Int]? = nil
    var anchor: ScrollTracker.Sample?   // scrolling PDF read from its file: where page and window were when the (static) word boxes were computed
}
/// A chunk read from a scrolling web page ("follow along" mode): the page's AXWebArea (its y is the scroll position), the visible rectangle,
/// and where this chunk ended in the page's paragraph list (the next fetch continues after it).
struct FollowInfo { let web: AXUIElement; let viewport: CGRect; var last: (norm: String, index: Int)?; var clip: AXUIElement? = nil }
struct Fingerprint { var pixels: [UInt8]?; var text: String? }

/// The reading engine: picks a text source per window, keeps the Speaker queue fed across pages, and follows the user.
final class Reader: ObservableObject {
    static let shared = Reader()
    private init() { ReaderProbe.startIfRequested() }
    /// Apps that turn pages with the right-arrow key (and show a page number).
    static let bookIDs: Set<String> = ["com.amazon.Lassen", "com.apple.iBooksX"]
    /// Targets for which "Turn pages automatically" applies: books plus Preview (PDFs).
    static let pagedIDs: Set<String> = bookIDs.union(["com.apple.Preview"])
    static let autoTurnKey = "autoTurnPages"

    weak var speaker: Speaker? { didSet { hookSpeaker() } }
    @Published private(set) var quickApps: [PickedWindow] = []
    /// App being read (nil for a plain selection) and, for Kindle, the page number; drives the popover status line.
    @Published private(set) var readingApp: String?
    @Published private(set) var pageNo: Int?
    /// True while the loaded target is a book / paged document; drives the "Turn pages automatically" toggle.
    @Published private(set) var isBookLike = false
    @Published var autoTurnPages: Bool = (UserDefaults.standard.object(forKey: Reader.autoTurnKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(autoTurnPages, forKey: Self.autoTurnKey)
            appLog("autoTurnPages = \(autoTurnPages)")
            if autoTurnPages, holding { holding = false; speaker?.notice = nil; prefetch() }
        }
    }
    /// Auto-turn is off and the current page has been read to its end; waiting for the user to turn the page.
    var holding = false
    var hasTarget: Bool { target != nil }

    var gen = 0
    var target: ReadTarget?
    var meta: [ChunkMeta] = []
    var chunkLead: [Int: [String]] = [:]   // per chunk: sentences before the queued ones on that page (skipped/overlap), for word alignment
    var chunkNo = 0, paraCounter = 0, onScreenChunk = 1
    var fetching = false, ended = false, ticking = false
    var advanceOnAppend = false
    var turnAt = Date()
    var lastSource = "ax"
    var lastStarted: Int?                // queue index of the sentence that started last
    var hlLagStart: Date?, hlLagChunk = -1   // first sentence of a new page started speaking (for the highlight lag log)
    var lastStartedChunk = 0
    /// Page-change detection is ignored (a) while our own turn is in flight and not yet settled, (b) until this time after it settled.
    var suppressUntil = Date.distantPast
    var turnSettled = false      // our own page turn has been seen on screen and held still; lastFP is the settled fingerprint
    var moving = false           // user moved the page: waiting for it to settle before re-reading from the top
    var lastSelCheck = Date.distantPast
    var confirming = false, turnDeferred = false   // a suspected page change is being checked: an automatic page turn waits for the verdict
    var suspectBackoff = Date.distantPast   // no new page check before this time (the window could not be read)
    var lastFP: Fingerprint?
    var lookahead: (chunk: Int, norms: [String])?   // AX text read from below the visible area before scrolling
    var speakerGen = -1
    var followMode = false               // reading a scrolling web page: text is fetched ahead, the page follows the spoken line
    var followLast: (norm: String, index: Int)?
    let fs = FollowState()
    private var lastSel: String?
    private var timer: Timer?
    private var hooked = false

    // MARK: Entry points

    func readSelection() {
        guard let speaker else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let sel = AXTextSource.selectedText()
            let app = AXTextSource.targetApp()
            let t = app.flatMap { Reader.windowForApp(pid: $0.processIdentifier, name: $0.localizedName ?? "", bundle: $0.bundleIdentifier) }
            DispatchQueue.main.async {
                if let sel {
                    self.cancel()
                    appLog("read selection: \(sel.count) chars")
                    speaker.load(text: sel); speaker.play(); ControlBarController.shared.show()
                } else if let t { self.start(t, useSaved: true) }
                else { self.fail("Nothing to read here"); appLog("read: no target window") }
            }
        }
    }

    func readWindowPicker() {
        WindowPicker.shared.present { w in
            guard let w else { return }
            // Don't start yet: let the user click the sentence to start from (Return = top of the page, Esc = cancel).
            PickStart.shared.begin(ReadTarget(pid: w.pid, appName: w.appName, bundleID: w.bundleID, title: w.title, windowID: w.windowID, frame: w.frame))
        }
    }

    /// Ends the "pick start point" mode by reading `t`: from the sentence under `p` (global top-left coords), or from the top of the visible text when `p` is nil.
    func startPicked(_ t0: ReadTarget, at p: CGPoint?) {
        guard let p else { start(t0, useSaved: false); return }   // Return = top of the visible text, as the chip says
        cancel()
        let g = gen
        target = t0
        speaker?.warmUp()
        speaker?.statusMessage = "Reading \(t0.appName)…"
        Task.detached {
            guard let t = Reader.currentWindow(t0), let c0 = await Reader.fetchChunk(t) else {
                let why = Reader.fetchIssue
                DispatchQueue.main.async { if g == self.gen { self.target = nil; self.fail(why); appLog("read: \(why) (\(t0.appName))") } }
                return
            }
            let c = MagicCleaner.shared.apply(c0, target: t)   // optional AI cleanup (only after an explicit click on the sparkles button)
            let fp = await Reader.fingerprint(t, source: c.source)
            let hitW = Reader.hitWord(p, words: c.words, pid: t.pid, anchor: c.anchor, tag: "pick-start: ")
            if hitW == nil { appLog("pick-start: no word under \(Int(p.x)),\(Int(p.y)) (window \(t.frame)); using the first word below it") }
            let wi = hitW ?? Reader.firstWordBelow(p, words: c.words)
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                self.target = t
                appLog("pick-start: click at \(Int(p.x)),\(Int(p.y)) → " + (wi.map { "word \($0) '\(c.words[$0].norm)'" } ?? "top of page"))
                self.begin(c, fp: fp, useSaved: false, startWord: wi)
            }
        }
    }

    /// First word (reading order) whose box lies below `p`: where to start when the click was not on text.
    static func firstWordBelow(_ p: CGPoint, words: [SourceWord]) -> Int? {
        words.indices.first { i in
            let w = words[i]
            guard let r = w.rect ?? WordMapper.axRect(w, live: w.ax.flatMap { AXTextSource.frame(of: $0) }) else { return false }
            return r.midY > p.y
        }
    }

    func read(picked w: PickedWindow) {
        start(ReadTarget(pid: w.pid, appName: w.appName, bundleID: w.bundleID, title: w.title, windowID: w.windowID, frame: w.frame), useSaved: true)
    }

    /// Debug: `--read-app "Preview"` or `--read-app "Preview:doc title"` (window title substring).
    func readApp(named spec: String) {
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        let name = parts[0]
        let want = parts.count > 1 ? parts[1] : nil
        // Several processes may share the name (a separate test instance); with a title, the process that has such a window is the one.
        var found: ReadTarget?
        let only = pid_t(ProcessInfo.processInfo.environment["RA_PID"] ?? "")   // debug: a separate Firefox test instance (its CG window title may be empty)
        for app in NSWorkspace.shared.runningApplications where app.localizedName == name && (only == nil || app.processIdentifier == only) {
            if let t = Reader.windowForApp(pid: app.processIdentifier, name: name, bundle: app.bundleIdentifier, titleContains: want, anySpace: true) { found = t; break }
        }
        guard let t = found else { appLog("read-app: no window for \(spec)"); return }
        AXTextSource.strictWindow = parts.count > 1; AXTextSource.strictTitle = want
        start(t, useSaved: true)
    }

    func refreshQuickApps() {
        quickApps = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let b = app.bundleIdentifier else { return nil }
            if let p = WindowPicker.shared.lastPicked(bundleID: b) { return p }
            guard Reader.bookIDs.contains(b), let t = Reader.windowForApp(pid: app.processIdentifier, name: app.localizedName ?? "Kindle", bundle: b) else { return nil }
            return PickedWindow(windowID: t.windowID, pid: t.pid, appName: t.appName, bundleID: b, title: t.title, frame: t.frame)
        }
    }

    func cancel() {
        gen += 1; confirming = false; turnDeferred = false; target = nil; timer?.invalidate(); timer = nil; fetching = false; moving = false; holding = false; advanceOnAppend = false
        readingApp = nil; pageNo = nil; isBookLike = false; Highlight.shared.clear(); Reader.resetBook(); lastStarted = nil
        followMode = false; followLast = nil; Reader.followWeb = nil; fs.reset(); AXFirefox.restore(); AXFirefox.reset()
    }

    /// Full stop (control bar close): speech, monitoring, prefetch, highlight and loaded text are all dropped. Saved positions are kept.
    func stopAll() {
        cancel()
        ClickJump.shared.mode = false
        speaker?.stop()
        appLog("stopped: reader target=\(hasTarget) app=\(readingApp ?? "nil") speaker=\(speaker?.status ?? "?") sentences=\(speaker?.sentenceCount ?? -1)")
    }

    /// Debug (--render-book): pretend a book is loaded so the toggle renders.
    func debugForceBook() { isBookLike = true }

    /// Surfaces a one-line problem in the popover status and the control bar caption.
    func fail(_ msg: String) {
        speaker?.statusMessage = msg
        speaker?.notice = nil
        ControlBarController.shared.show()
    }

    // MARK: Session

    func start(_ t0: ReadTarget, useSaved: Bool) {
        cancel()
        let g = gen
        target = t0
        speaker?.warmUp()
        speaker?.statusMessage = "Reading \(t0.appName)…"
        Task.detached {
            guard let t = Reader.currentWindow(t0), let c0 = await Reader.fetchChunk(t, words: false) else {
                let why = Reader.fetchIssue
                DispatchQueue.main.async { if g == self.gen { self.target = nil; self.fail(why); appLog("read: \(why) (\(t0.appName))") } }
                return
            }
            let c = MagicCleaner.shared.apply(c0, target: t)
            let fp = await Reader.fingerprint(t, source: c.source)
            DispatchQueue.main.async { if g == self.gen { self.target = t; self.begin(c, fp: fp, useSaved: useSaved) } }
        }
    }

    func begin(_ c: Chunk, fp: Fingerprint, useSaved: Bool, startWord: Int? = nil) {
        guard let speaker, let t = target else { return }
        meta = []; chunkNo = 1; onScreenChunk = 1; paraCounter = 0; ended = false; fetching = false; advanceOnAppend = false
        moving = false; turnSettled = false; suppressUntil = Date().addingTimeInterval(0.3)
        lastSource = c.source; lastFP = fp
        followMode = c.follow != nil; followLast = c.follow?.last; Reader.followWeb = c.follow?.web
        fs.reset(); fs.web = c.follow?.web; fs.clipEl = c.follow?.clip; fs.viewport = c.follow?.viewport ?? .zero
        if followMode { startFollowTracking(t) }
        var items = ingest(c, first: true).items
        var lead: [String] = []
        guard !items.isEmpty else { fail("Nothing to read here"); return }
        readingApp = t.appName; pageNo = Reader.bookIDs.contains(t.bundleID ?? "") ? 1 : nil
        isBookLike = Reader.pagedIDs.contains(t.bundleID ?? "") || followMode; holding = false
        var starts = Reader.sentenceStarts(items.map(\.text), words: c.words)
        if let w = startWord, let k = Reader.sentenceOfWord(w, texts: items.map(\.text), words: c.words), k > 0 {
            appLog("jump: starting at sentence \(k) of visible text")
            lead = items.prefix(k).map(\.text)
            items.removeFirst(k); starts.removeFirst(k)
        } else if startWord == nil, useSaved, let saved = UserDefaults.standard.dictionary(forKey: posKey(t)), let s = saved["s"] as? String,
           let i = items.firstIndex(where: { Reader.norm($0.text) == Reader.norm(s) }), i > 0 {
            appLog("resume: starting at saved sentence #\(i) of visible text")
            lead = items.prefix(i).map(\.text)
            items.removeFirst(i); starts.removeFirst(i)
        }
        meta = []; chunkLead = [:]; register(items, c, starts: starts, lead: lead)
        speaker.load(items: items.map { SpeakItem(text: $0.text, paragraph: $0.para) })
        speakerGen = speaker.loadGeneration
        ClickJump.shared.start()
        lastSel = Reader.axSelection(pid: t.pid)
        appLog("reading \(t.appName) '\(t.title ?? "")' source=\(c.source) chunk=1 sentences=\(items.count)")
        speaker.play(); ControlBarController.shared.show()
        if c.source == "axbook", c.words.isEmpty, let raw = c.raw { loadBookWords(chunk: chunkNo, raw: raw) }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.tick() }
        scheduleLookahead()
    }

    func register(_ items: [QItem], _ c: Chunk, starts: [Int]? = nil, lead: [String] = []) {
        PDFText.commit(c)
        if chunkLead[chunkNo] == nil { chunkLead[chunkNo] = lead }
        let st = starts ?? Reader.sentenceStarts(items.map(\.text), words: c.words, lead: lead)
        meta += items.enumerated().map { (n, it) in
            let last = WordMapper.tokenize(it.text).last { !$0.norm.isEmpty }
            return ChunkMeta(norm: Reader.norm(it.text), source: c.source, chunk: chunkNo, frame: it.frame, words: c.words, win: c.win,
                             text: it.text, partial: it.partial, lastLoc: last?.range.location, lastWord: last?.text ?? "", para: it.para, wordStart: st[n], anchor: c.anchor, clip: c.follow?.viewport)
        }
    }

    // MARK: Chunk processing (dedupe, paragraph numbering, split sentences)

    static func norm(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
    private static let terminals = Set(".!?…\"”’)»")

    /// `novel` is false when nothing new remained after removing the overlap with what was already queued.
    /// A trailing unterminated sentence is returned as its own item with `partial` set (spoken up to the page's last word);
    /// the next page's first fragment is then spoken as the remainder, with any scrolled overlap of the fragment removed.
    private func ingest(_ c: Chunk, first: Bool) -> (items: [QItem], novel: Bool, dropped: Int, lead: [String]) {
        var s: [QItem] = []
        for (i, p) in c.paras.enumerated() {
            for sent in Speaker.split(p) { s.append((sent, paraCounter + i, c.frames[i], false)) }
        }
        var dropped = 0, lead: [String] = []
        if !first {
            var qm = Array(meta.suffix(60))
            let frag = qm.last?.partial == true ? qm.removeLast() : nil
            let q = qm.map(\.norm), n = s.map { Reader.norm($0.text) }
            for k in stride(from: min(q.count, n.count), through: 1, by: -1) where Array(q.suffix(k)) == Array(n.prefix(k)) {
                dropped = k; break
            }
            lead = s.prefix(dropped).map(\.text)
            s.removeFirst(dropped)
            if let frag, let f = s.first, Reader.norm(f.text).hasPrefix(frag.norm) {   // scrolled overlap: the fragment is repeated at the top
                if let rest = Reader.dropWords(f.text, normPrefix: frag.norm) {
                    lead.append(String(f.text.dropLast(rest.count)))
                    s[0].text = rest
                } else { lead.append(f.text); s.removeFirst() }
                dropped += 1
            }
        }
        let novel = !s.isEmpty
        paraCounter += c.paras.count
        if c.follow == nil, let last = s.last, let ch = last.text.last, !Reader.terminals.contains(ch), !Reader.isHeading(last.text, in: c) { s[s.count - 1].partial = true }
        return (s, novel, dropped, lead)
    }

    /// `text` without its leading words whose normalised form makes up `normPrefix`; nil if nothing is left.
    private static func dropWords(_ text: String, normPrefix: String) -> String? {
        var acc = ""
        for t in WordMapper.tokenize(text) {
            if acc.count >= normPrefix.count { return String(text[Range(NSRange(location: t.range.location, length: (text as NSString).length - t.range.location), in: text)!]) }
            acc += t.norm
        }
        return nil
    }

    /// A short, capitalised, unterminated last paragraph that follows a finished one is a heading: speak it alone, not as a split sentence.
    private static func isHeading(_ text: String, in c: Chunk) -> Bool {
        guard c.paras.count > 1, let p = c.paras.last?.trimmingCharacters(in: .whitespacesAndNewlines), p == text,
              let prev = c.paras[c.paras.count - 2].last, terminals.contains(prev),
              let first = p.first, first.isUppercase || first.isNumber, let end = p.last, !",;:-–—".contains(end) else { return false }
        return p.split(whereSeparator: \.isWhitespace).count <= 10
    }

    // MARK: Page turning (only once the last on-page word has started being spoken)

    private func sentenceStarted(_ i: Int, _ text: String) {
        guard let speaker, speaker.loadGeneration == speakerGen, i < meta.count, let t = target else { return }
        let m = meta[i]
        let restart = speaker.voiceRestartIndex == i
        speaker.voiceRestartIndex = nil
        if restart { SelfTest.shared.voiceRestart() } else { SelfTest.shared.record(text) }
        appLog("spoken #\(i)\(restart ? " (restarted after voice switch)" : "") src=\(m.source) chunk=\(m.chunk)\(m.partial ? " (split)" : ""): \(text.prefix(70))")
        lastStarted = i
        if m.chunk != lastStartedChunk { lastStartedChunk = m.chunk; hlLagStart = Date(); hlLagChunk = m.chunk }
        UserDefaults.standard.set(["s": text, "i": i], forKey: posKey(t))
        if followMode || (!fetching && m.chunk == onScreenChunk) {   // a scrolling page keeps all fetched text on screen (live AX frames)
            Highlight.shared.begin(id: i, sentence: text, words: m.words, win: m.win, windowID: t.windowID, frame: m.frame, clip: m.clip, wordStart: m.wordStart, anchor: m.anchor)
        } else { Highlight.shared.clear() }   // page is being turned / content on screen is not this sentence's page
        if followMode, autoTurnPages, !fetching, !ended, !holding, let lastPara = meta.last?.para, lastPara - m.para <= 2 { prefetchFollow("within 2 paragraphs of the end") }
    }

    /// Word callback: the final word of the last queued sentence is the last word on the page.
    private func wordStarted(_ i: Int, _ r: NSRange) {
        Highlight.shared.word(sentence: i, range: r)
        guard let speaker, speaker.loadGeneration == speakerGen, target != nil, !fetching, !ended, !holding,
              i == meta.count - 1, i == speaker.sentenceCount - 1, let loc = meta[i].lastLoc, r.location + r.length > loc else { return }
        requestTurn("turn requested at word '\(meta[i].lastWord)' (last on page)")
    }

    /// Turns the page (or, with auto-turn off on a book/PDF, holds at the end of the page).
    func requestTurn(_ why: String) {
        if confirming { turnDeferred = true; return }
        if autoTurnPages || !isBookLike { appLog(why); prefetch() }
        else { holding = true; appLog("auto-turn off: holding at end of page \(chunkNo) (\(why))") }
    }

    private func queueEnded() {
        guard target != nil, let speaker, speaker.loadGeneration == speakerGen else { return }
        SelfTest.shared.queueEnded(documentEnded: ended)
        if !holding && !fetching && !ended { requestTurn("turn requested after last sentence finished (no word callback)") }
        guard holding else { return }
        Highlight.shared.clear()
        speaker.notice = followMode ? "End of visible text — scroll to continue" : "End of page — turn the page to continue"
        appLog("end of page: paused, waiting for the user to turn the page")
    }

    /// Forward skip in the last loaded paragraph: silence now, turn the page right away, and play from the first new sentence.
    func skipToNextChunk() {
        guard let speaker, target != nil, speaker.loadGeneration == speakerGen, !ended else { return }
        advanceOnAppend = true
        if fetching { return }
        appLog("skip: next paragraph is on the next page, turning now")
        holding = false; speaker.notice = nil; speaker.hold()
        prefetch()
    }

    private func prefetch() {
        if followMode { prefetchFollow("requested"); return }
        guard let t0 = target else { return }
        fetching = true; turnAt = Date()
        PDFText.advance = PDFText.active   // a PDF read from its file continues after the last queued line
        TL.begin("turn"); speaker?.prepareForTurn()
        Highlight.shared.clear()
        let g = gen, book = lastSource == "axbook", oldRaw = Reader.bookRaw, ocr = lastSource == "ocr", before = lastFP?.pixels, oldText = lastFP?.text
        let fake = ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] != nil
        let alive: () -> Bool = { DispatchQueue.main.sync { g == self.gen } }   // only called off the main thread
        turnSettled = false; suppressUntil = .distantFuture
        let early: (([String]) -> Void)? = ocr && Fast.on ? { [weak self] s in DispatchQueue.main.async { if let self, g == self.gen { self.speaker?.speculate(s, urgent: true) } } } : nil
        Task.detached {
            guard let t = Reader.currentWindow(t0) else { DispatchQueue.main.async { self.windowGone() }; return }
            let path: String
            if !fake && !Reader.ensurePostEvent() {
                DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = "Turning pages needs Accessibility permission"; PermissionsModel.shared.refresh() } }
            }
            if fake {
                path = "fake"; TL.mark("key"); TL.mark("changed")
                Reader.fakeIndex += 1   // the fake window turned its page by itself (ours: recognised below, unlike a manual change)
                let fp = Fingerprint(pixels: nil, text: "fake\(Reader.fakeIndex)")
                DispatchQueue.main.async { if g == self.gen { self.lastFP = fp; self.turnSettled = true; self.suppressUntil = Date().addingTimeInterval(0.3) } }
            }
            else if book { path = await self.turnBook(t, old: oldRaw, g: g) }
            else if ocr {
                var r = await Reader.turnOCRPage(t, before: before)
                // The window cannot be captured (covered / other Space / minimized): keep holding here, without stopping or ending, and look
                // again every second. Once it can be seen, a changed picture means the key worked; an unchanged one gets the key again.
                var waited = false
                while r.path == "uncapturable" {
                    if !waited { waited = true; DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = "Window not visible — waiting" } } }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard alive(), let t2 = Reader.currentWindow(t0) else { if alive() { DispatchQueue.main.async { self.windowGone() } }; return }
                    guard let now = await Reader.thumb(t2.windowID) else { continue }
                    if let b = before, Reader.diff(b, now) > 3 {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        r = ("bg-key", await Reader.thumb(t2.windowID) ?? now)
                    } else { r = await Reader.turnOCRPage(t2, before: now) }
                }
                if waited { appLog("page turn: window capturable again"); DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = nil } } }
                path = r.path
                if let px = r.settled {   // our own change has been seen and held still: from here on, any further change is the user's
                    DispatchQueue.main.async { if g == self.gen { self.lastFP = Fingerprint(pixels: px, text: nil); self.turnSettled = true; self.suppressUntil = Date().addingTimeInterval(0.3) } }
                }
            }
            else { Reader.postKey(Reader.pageKey(t), pid: t.pid); TL.mark("key"); try? await Task.sleep(nanoseconds: Fast.on ? 120_000_000 : 200_000_000); TL.mark("changed"); path = "ax-key" }
            var c = await Reader.fetchChunk(t, early: early, words: false)
            // Window not capturable / blank right now: hold (the end of the document is not declared) and retry until it can be read.
            var retried = false
            while c == nil, Reader.fetchTransient, alive(), Reader.currentWindow(t0) != nil {
                if !retried { retried = true; appLog("page text: window cannot be captured right now (\(Reader.fetchIssue)); retrying every 1.5 s"); DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = "Window not visible — waiting" } } }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                c = await Reader.fetchChunk(t, early: early, words: false)
            }
            if retried { DispatchQueue.main.async { if g == self.gen { self.speaker?.notice = nil } } }
            guard alive() else { return }
            // AX: the scroll may not have landed yet (same first text as before the key); look again a few times.
            var tries = 0
            while Fast.on, !fake, path == "ax-key", let c0 = c, c0.source == "ax", Reader.axFingerprint(c0).text == oldText, tries < 4 {
                tries += 1; try? await Task.sleep(nanoseconds: 150_000_000); c = await Reader.fetchChunk(t)
            }
            TL.mark("text")
            let final = c
            var axFP = (final?.source == "ax" || final?.source == "axbook") ? final.map { Reader.axFingerprint($0) } : nil
            var oldFP: Fingerprint?
            if !Fast.on { oldFP = await Reader.fingerprint(t, source: final?.source ?? "ocr"); axFP = oldFP.flatMap { $0.pixels == nil ? $0 : nil } }   // baseline: fingerprint before queuing
            let axFPf = axFP, oldFPf = oldFP
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                self.fetching = false
                if !self.turnSettled { self.suppressUntil = Date().addingTimeInterval(axFPf != nil ? 0.6 : 0.3) }   // AX: scroll animation tail
                if !self.turnSettled, let axFP = axFPf { self.lastFP = axFP }
                self.append(final, path: path)
                if !self.turnSettled, let oldFP = oldFPf, oldFP.pixels != nil { self.lastFP = oldFP }
                if !self.turnSettled, axFPf == nil, oldFPf == nil {   // thumbnail fingerprint is taken after the page is queued, off the critical path
                    Task.detached {
                        let fp = await Reader.fingerprint(t, source: "ocr")
                        DispatchQueue.main.async { if g == self.gen { self.lastFP = fp } }
                    }
                }
            }
        }
    }

    func append(_ c: Chunk?, path: String) {
        guard let speaker else { return }
        guard let c else { finishDocument("fetch failed: \(Reader.fetchIssue)"); return }
        chunkNo += 1; lastSource = c.source
        if pageNo != nil { pageNo = chunkNo }
        if let f = c.follow { followLast = f.last ?? followLast; fs.viewport = f.viewport }
        let r = ingest(c, first: false)
        if !r.novel { finishDocument(followMode ? "no more text below the last paragraph read" : "no new text after page turn (\(path))"); return }
        onScreenChunk = chunkNo
        register(r.items, c, lead: r.lead)
        let old = speaker.sentenceCount, adv = advanceOnAppend
        advanceOnAppend = false
        TL.expect(old)
        verifyLookahead(r.items)
        if c.source == "axbook", c.words.isEmpty, let raw = c.raw { loadBookWords(chunk: chunkNo, raw: raw) }
        speaker.append(items: r.items.map { SpeakItem(text: $0.text, paragraph: $0.para) })
        if adv && speaker.isSpeaking && speaker.currentIndex < old { speaker.jump(to: old) }   // skip pressed while the page was already loading
        appLog("chunk \(chunkNo) src=\(c.source) path=\(path): +\(r.items.count) sentences, deduped \(r.dropped), \(Int(Date().timeIntervalSince(turnAt) * 1000)) ms after turn request")
        scheduleLookahead()
    }

    func finishDocument(_ why: String) {
        ended = true; advanceOnAppend = false
        appLog("end of document: \(why)")
        SelfTest.shared.documentEnded()
    }

    func windowGone() {
        fetching = false
        guard let speaker, !speaker.isPaused else { return }
        appLog("window closed: pausing"); speaker.pause(); speaker.notice = "Window closed — paused"
    }

    // MARK: Following the user, auto-pause

    /// Our own page turn is ignored from the key press until it has been seen on screen and held still (3 s cap), plus a short tail.
    var detectionAllowed: Bool {
        if fetching && !turnSettled && Date().timeIntervalSince(turnAt) >= 3 { return true }
        return Date() >= suppressUntil
    }

    private func tick() {
        guard let speaker, let t = target, !moving, !ticking else { return }
        if speaker.loadGeneration != speakerGen { cancel(); return }
        if !fetching, Reader.currentWindow(t) == nil { windowGone(); return }
        guard holding || fetching || (speaker.isSpeaking && !speaker.isPaused) else { return }
        if !fetching, Date().timeIntervalSince(lastSelCheck) >= 1 {   // AX selection query is synchronous: keep it at 1 Hz
            lastSelCheck = Date()
            if let sel = Reader.axSelection(pid: t.pid) {
                if sel != lastSel {
                    lastSel = sel
                    appLog("user selected new text: jumping to selection (\(sel.count) chars)")
                    cancel(); speaker.load(text: sel); speaker.play(); return
                }
            } else { lastSel = nil }
        }
        if followMode { followStep(t); return }
        guard detectionAllowed, Date() >= suspectBackoff else { return }
        ticking = true
        let g = gen, src = lastSource
        Task.detached {
            let fp = await Reader.fingerprint(t, source: src)
            DispatchQueue.main.async {
                self.ticking = false
                guard g == self.gen, !self.moving, self.detectionAllowed, let old = self.lastFP, Reader.changed(old, fp) else { return }
                if Reader.isUnknown(fp) { return }
                self.confirmMove(t, fp: fp)
            }
        }
    }

    private func hookSpeaker() {
        guard let speaker, !hooked else { return }
        hooked = true
        speaker.onSentenceStart = { [weak self] i, t in self?.sentenceStarted(i, t) }
        speaker.onQueueEnd = { [weak self] in self?.queueEnded() }
        speaker.onWordAt = { [weak self] i, r in self?.wordStarted(i, r) }
        speaker.onNeedNext = { [weak self] in self?.skipToNextChunk() }
        let pause = { [weak self] (why: String) in
            guard let sp = self?.speaker, sp.isSpeaking, !sp.isPaused else { return }
            appLog("auto-pause: \(why)"); sp.pause()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, a.processIdentifier == self?.target?.pid { pause("app quit") }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in pause("sleep") }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in pause("screen locked") }
    }

    private func posKey(_ t: ReadTarget) -> String { "pos|\(t.bundleID ?? t.appName)|\(t.title ?? "")" }
}
