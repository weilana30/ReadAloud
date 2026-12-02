import AppKit
import Combine

/// Word-level reading highlight: click-through panel over the target window with a gliding accent-tinted pill on the
/// current word and a fainter tint under the current sentence's lines (see HighlightView). On by default.
final class Highlight: ObservableObject {
    static let shared = Highlight()
    static let key = "highlightSentence"
    /// Test hook (env RA_HL_IGNORE_OCCLUSION): other windows in front never clip the highlight (measure the logic on a shared screen).
    static let ignoreOcclusion = ProcessInfo.processInfo.environment["RA_HL_IGNORE_OCCLUSION"] != nil

    @Published var enabled: Bool = (UserDefaults.standard.object(forKey: Highlight.key) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key); refresh() }
    }

    private struct Ctx {
        let id: Int
        var win: CGRect          // window frame (global, top-left) the rects were captured in
        let windowID: CGWindowID
        let frame: CGRect?       // coarse fallback: source frame of the sentence
        let sentence: String
        let words: [SourceWord]
        let wordStart: Int       // expected index of the sentence's first word in `words` (disambiguates repeated phrases)
        var clip: CGRect?        // visible part of a scrolling page: nothing is drawn outside it (toolbar, status bar)
        var fixed: ScrollTracker.Sample?   // static boxes (PDF page mapping): exact for this sample, not for 'now'
        var map: SentenceMap?
    }
    private var ctx: Ctx?
    private var wordLoc: Int?
    private var active = false
    private var panel: NSPanel?
    private var view: HighlightView?
    private var bag = Set<AnyCancellable>()
    private var timer: Timer?
    private var lastLogged = ""
    private var hideGen = 0
    // hl-vis: instrumentation (hide / show decisions and per-word coverage)
    private var visState = "", visSince = Date()
    private var covTotal = 0, covShown = 0, covCur: (id: Int, shown: Bool)?, covReasons: [String: Int] = [:], covLastReason = "none", covOcc = 0
    /// Logs a change of the overlay's visibility state with its reason (not every refresh).
    private func vis(_ state: String, _ reason: String) {
        let k = state + ":" + reason
        if k != visState {
            appLog("[\(getpid())] hl-vis: \(state) (\(reason)) after \(String(format: "%.2f", Date().timeIntervalSince(visSince))) s in previous state")
            visState = k; visSince = Date()
        }
        if state == "hidden" { covLastReason = reason.replacingOccurrences(of: "nothing to draw: ", with: "") }
    }
    /// A word span is over: counts it as covered when the pill was drawn at any time during it.
    private func finishWord() {
        guard let c = covCur else { return }
        covCur = nil; covTotal += 1
        if c.shown { covShown += 1 } else if covLastReason.hasPrefix("covered") { covOcc += 1 } else { covReasons[covLastReason, default: 0] += 1 }
        if covTotal % 50 == 0 { logCoverage() }
    }
    func logCoverage() {
        guard covTotal > 0 else { return }
        appLog("[\(getpid())] hl-vis: coverage \(covShown)/\(covTotal) words = \(covShown * 100 / covTotal)% visible, \(covOcc) hidden by other windows (genuine occlusion) -> \(covShown * 100 / max(1, covTotal - covOcc))% of unoccluded words; misses by reason \(covReasons.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))")
    }

    /// Follows the speaker: visible only while speaking and not paused; moves with each spoken word.
    func attach(speaker: Speaker) {
        Publishers.CombineLatest(speaker.$isSpeaking, speaker.$isPaused)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sp, pa in self?.active = sp && !pa; self?.refresh() }
            .store(in: &bag)
        HighlightDemo.runIfRequested()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in if self?.ctx != nil { self?.refresh() } }
    }

    /// A word of sentence `id` started (character range inside that sentence). Callbacks of another sentence (the previous one finishing, a
    /// stale estimate) must not move the pill inside the current one.
    func word(sentence id: Int, range r: NSRange) {
        guard let c = ctx, c.id == id else { return }
        finishWord()
        wordLoc = r.location
        covCur = (id, false)
        refresh()
    }

    /// A sentence started: maps its words to screen rects in the background, then shows them.
    func begin(id: Int, sentence: String, words: [SourceWord], win: CGRect, windowID: CGWindowID, frame: CGRect?, clip: CGRect? = nil, wordStart: Int = 0, anchor fixed: ScrollTracker.Sample? = nil) {
        ctx = Ctx(id: id, win: win, windowID: windowID, frame: frame, sentence: sentence, words: words, wordStart: wordStart, clip: clip, fixed: fixed, map: nil)
        wordLoc = nil
        refresh()
        guard enabled else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let s0 = fixed ?? (ScrollTracker.shared.active ? ScrollTracker.shared.latest : nil)   // where the page was when the boxes were read
            let m = WordMapper.build(sentence: sentence, words: words, fallbackFrame: frame, from: wordStart)
            DispatchQueue.main.async {
                guard self.ctx?.id == id else { return }
                let src = m.wordSource.prefix(40).map { $0.map(String.init) ?? "-" }.joined(separator: ",")
                appLog("[\(getpid())] hl align #\(id): wordStart=\(wordStart) of \(words.count) -> source words \(m.span.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "none"); tokens->source \(src)")
                self.ctx?.map = m
                self.adopt(s0)
                let real = m.words.filter { !WordMapper.norm($0.text).isEmpty }
                let have = real.filter { !$0.rects.isEmpty }.count, exact = real.filter { !$0.rects.isEmpty && !$0.approx }.count
                let missing = real.filter { $0.rects.isEmpty }.map(\.text).prefix(8).joined(separator: " ")
                appLog("[\(getpid())] hl map #\(id): exact \(exact)/\(real.count) (\(real.isEmpty ? 100 : exact * 100 / real.count)%), interpolated \(m.approxCount), drawable \(have)/\(real.count), \(m.lines.count) tint rects" + (missing.isEmpty ? "" : " | no box: \(missing)"))
                Reader.shared.highlightMapped(id: id, exact: m.exactCount, total: m.words.count)
                self.refresh()
            }
        }
    }

    /// Hides the overlay until the next sentence starts (stopped, page turning, content moved).
    func clear() { appLog("[\(getpid())] hl-vis: clear() (ctx \(ctx.map { "#\($0.id)" } ?? "none"))"); finishWord(); ctx = nil; wordLoc = nil; shiftDy = 0; anchor = nil; view?.setScrollShift(0); refresh() }

    // MARK: Following a scrolling page

    private var shiftDy: CGFloat = 0
    private var anchor: ScrollTracker.Sample?    // tracker sample at which the displayed boxes (and window frame) were read
    private var tracked: ScrollTracker.Sample?   // newest tracker sample (main thread)
    private var shownWin = CGRect.zero           // window frame the displayed boxes are relative to (while tracked)

    /// How far everything drawn has to move (screen points) to match the page and window as they are now.
    private var shift: CGPoint {
        guard let a = anchor, let t = tracked else { return .zero }
        return CGPoint(x: t.origin.x - a.origin.x, y: t.origin.y - a.origin.y + (t.rel - a.rel))
    }

    /// The boxes were just (re)read while the page was at `s`: they are exact for that moment; whatever the page did since is applied on top.
    private func adopt(_ s: ScrollTracker.Sample?) {
        guard let s else { view?.retarget(from: shiftDy, to: 0); shiftDy = 0; anchor = nil; return }
        if tracked == nil { tracked = s }
        let newDy = (tracked?.rel ?? s.rel) - s.rel
        view?.retarget(from: shiftDy, to: newDy)
        shiftDy = newDy; anchor = s
        shownWin = CGRect(origin: s.origin, size: s.size)
        ctx?.win = shownWin; ctx?.clip = s.viewport
        if let p = panel { p.setFrame(panelFrame(shownWin), display: false) }
    }

    /// The page scrolled and/or the window moved (tracker, main thread): everything drawn moves by the measured delta in this same pass,
    /// the overlay panel travels with the window. No re-mapping here; exact boxes are re-read when the movement has settled (`rebuild`).
    func track(_ s: ScrollTracker.Sample) {
        tracked = s
        guard let a = anchor else { return }
        shiftDy = s.rel - a.rel
        view?.setScrollShift(shiftDy)
        if let p = panel, p.isVisible { p.setFrame(panelFrame(shownWin), display: false) }
    }

    /// AppKit frame of the overlay panel for a window at `win` (as read at the anchor), moved along with the window since then.
    private func panelFrame(_ win: CGRect) -> NSRect {
        let ph = NSScreen.screens.first?.frame.height ?? 0
        var o = win.origin
        if let a = anchor, let t = tracked { o.x += t.origin.x - a.origin.x; o.y += t.origin.y - a.origin.y }
        return NSRect(x: o.x, y: ph - (o.y + win.height), width: win.width, height: win.height)
    }

    /// Screen rect of the word being spoken (from the last mapping; call after `rebuild` when the page has scrolled).
    func currentWordRect() -> CGRect? {
        guard let c = ctx, let m = c.map, let loc = wordLoc, let i = m.index(of: loc) else { return nil }
        return m.words[i].rects.first
    }

    /// The word being spoken where it is on screen right now (page scroll and window moves applied), and how far along its line it is
    /// (0...1, nil when the line is not known).
    func currentWordGeometry() -> (rect: CGRect, frac: CGFloat?)? {
        guard let c = ctx, let m = c.map, let loc = wordLoc, let i = m.index(of: loc) else { return nil }
        guard let r0 = m.words[i].rects.first ?? (0..<i).reversed().compactMap({ m.words[$0].rects.first }).first else { return nil }
        let sh = shift
        let r = r0.offsetBy(dx: sh.x, dy: sh.y)
        var frac: CGFloat?
        if let l = m.lines.first(where: { $0.minY - 2 <= r0.midY && $0.maxY + 2 >= r0.midY }), l.width > r0.width * 4 {
            frac = min(1, max(0, (r0.midX - l.minX) / l.width))
        }
        return (r, frac)
    }

    /// Test hook (env RA_TRACK_PROBE): where the overlay draws the current word now (scroll / window shifts applied) against where Accessibility
    /// puts that word right now; reports the difference in points.
    func probeAlignment(_ done: @escaping (String) -> Void) {
        guard let c = ctx, c.map != nil, let loc = wordLoc else { return }
        let id = c.id
        DispatchQueue.global(qos: .userInitiated).async {
            let m = WordMapper.build(sentence: c.sentence, words: c.words, fallbackFrame: c.frame, from: c.wordStart)
            DispatchQueue.main.async {
                guard self.ctx?.id == id, self.wordLoc == loc, let i = m.index(of: loc), let fresh = m.words[i].rects.first, let g = self.currentWordGeometry() else { return }
                done(String(format: "word '%@' shown %d,%d vs AX %d,%d: dx %+.1f dy %+.1f pt (shift %+.1f,%+.1f)", m.words[i].text, Int(g.rect.minX), Int(g.rect.minY), Int(fresh.minX), Int(fresh.minY),
                            g.rect.minX - fresh.minX, g.rect.minY - fresh.minY, self.shift.x, self.shift.y))
            }
        }
    }

    /// While the page scrolls under the overlay: moves everything by `dy` screen points (cumulative since the scroll began) without re-mapping.
    func scrollShift(_ dy: CGFloat) { shiftDy = dy; view?.setScrollShift(dy) }

    /// The page has moved: re-reads the current sentence's word boxes from Accessibility (element frames are live), then drops the temporary shift.
    func rebuild(done: (() -> Void)? = nil) {
        guard let c = ctx, enabled else { done?(); return }
        let id = c.id
        DispatchQueue.global(qos: .userInitiated).async {
            let s0 = c.fixed ?? (ScrollTracker.shared.active ? ScrollTracker.shared.latest : nil)
            let m = WordMapper.build(sentence: c.sentence, words: c.words, fallbackFrame: c.frame, from: c.wordStart)
            DispatchQueue.main.async {
                if self.ctx?.id == id { self.ctx?.map = m; self.adopt(s0); self.refresh() }
                done?()
            }
        }
    }

    private func refresh() {
        // Between sentences the next word map is built asynchronously: keep what is on screen instead of flickering.
        if enabled, active, let c = ctx, c.map == nil, view?.isShowing == true, windowOrder(c) != nil { return }
        guard enabled else { vis("hidden", "disabled"); hide(); return }
        guard active else { vis("hidden", "not speaking / paused"); hide(); return }
        guard let c = ctx else { vis("hidden", "no sentence context (cleared)"); hide(); return }
        guard let order = windowOrder(c) else { vis("hidden", "window check failed: \(whyNoOrder)"); hide(); return }
        let win = anchor != nil ? shownWin : c.win
        let sh = shift
        // Boxes are in page coordinates as read; other windows are in coordinates as they are now: compare in the latter, keep the former.
        func visible(_ r: CGRect) -> [CGRect] {
            clip(r.offsetBy(dx: sh.x, dy: sh.y), order: order).map { $0.offsetBy(dx: -sh.x, dy: -sh.y) }
        }
        // A sentence without a single placed word (no usable boxes) still gets its coarse source frame as tint instead of nothing. Rects are tested against the window as they are NOW (shifted): text scrolling into view was dropped when its unshifted box lay outside the window.
        let tintSrc = (c.map?.lines.isEmpty == false) ? c.map!.lines : (c.frame.map { [$0] } ?? [])
        var sentence = tintSrc.filter { $0.width > 4 && $0.height > 4 && win.intersects($0.offsetBy(dx: sh.x, dy: sh.y)) }.flatMap(visible)
        var word: [CGRect] = []
        if let m = c.map, let loc = wordLoc, let i = m.index(of: loc) {
            word = m.words[i].rects.flatMap(visible)
            // A word that could not be placed keeps the pill on the nearest earlier word instead of dropping it.
            if word.isEmpty, let p = (0..<i).reversed().first(where: { !m.words[$0].rects.isEmpty }) { word = m.words[p].rects.flatMap(visible) }
            let key = "\(c.id):\(i)"
            if key != lastLogged {
                lastLogged = key
                let st = WordMapper.norm(m.words[i].text).isEmpty ? "punct" : m.words[i].rects.isEmpty ? "NONE" : (m.words[i].approx ? "approx" : "exact")
                let srcIdx = i < m.wordSource.count ? (m.wordSource[i].map(String.init) ?? "-") : "-"
                appLog("[\(getpid())] hlstat #\(c.id) w\(i) '\(m.words[i].text)' \(st) src=\(srcIdx)")
                let r = m.words[i].rects.first.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "none"
                appLog("hl word '\(m.words[i].text)' rect=\(r)")
            }
        }
        if c.map == nil { sentence = [] }   // don't flash a coarse box while the word map is still being computed
        var why = "map pending"
        if let m = c.map {
            if let loc = wordLoc, let i = m.index(of: loc) { why = m.words[i].rects.isEmpty ? "word has no box (and none earlier)" : "covered by a window above" }
            else { why = wordLoc == nil ? "no word started yet" : "word not in map" }
        }
        guard !sentence.isEmpty || !word.isEmpty else {
            vis("hidden", "nothing to draw: \(why)")
            hide(); return
        }
        vis("shown", word.isEmpty ? "sentence tint only: \(why)" : "word pill")
        if word.isEmpty { covLastReason = why }
        if !word.isEmpty, covCur != nil {
            let inClip = c.clip.map { cl in word.contains { $0.offsetBy(dx: sh.x, dy: sh.y).intersects(cl) } } ?? true
            if inClip { covCur?.shown = true } else { covLastReason = "pill outside viewport clip (shift \(Int(sh.y)))" }
        }
        let p = panel ?? makePanel()
        let f = panelFrame(win)
        if p.frame != f { p.setFrame(f, display: false) }
        let lc = c.clip.map { CGRect(x: $0.minX - win.minX, y: win.height - ($0.maxY - win.minY), width: $0.width, height: $0.height) }
        view?.update(sentence: sentence, word: word, origin: win.origin, height: win.height, clip: lc)
        hideGen += 1
        if !p.isVisible { p.orderFrontRegardless() }
    }

    private func hide() {
        view?.update(sentence: [], word: [], origin: .zero, height: 0, clip: nil)
        hideGen += 1
        let g = hideGen
        // Let the fade-out finish before the panel leaves the screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            if let self, g == self.hideGen, let p = self.panel, p.isVisible { p.orderOut(nil) }
        }
    }

    /// Debug/demo hooks (--demo-highlight): drive the overlay without a speaker.
    func debugActivate() { active = true; refresh() }
    func debugSetWord(_ loc: Int?) { wordLoc = loc; refresh() }

    /// Front-to-back normal windows above (and including) the target; nil if the target is not on screen or has moved.
    private var whyNoOrder = ""
    private func windowOrder(_ c: Ctx) -> [CGRect]? {
        let opts: CGWindowListOption = ProcessInfo.processInfo.environment["RA_HL_ANYSPACE"] != nil ? [.optionAll, .excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements]   // env: test windows on another Space
        let list = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
        let me = ProcessInfo.processInfo.processIdentifier
        var above: [CGRect] = []
        for d in list {
            guard let info = Reader.windowInfo(d) else { continue }
            if info.id == c.windowID {
                if anchor != nil {   // tracked: the overlay follows the window's position; only a different size (resize in progress) hides it until re-mapped
                    let ok = abs(info.frame.width - shownWin.width) < 2 && abs(info.frame.height - shownWin.height) < 2
                    if !ok { whyNoOrder = "tracked window size \(Int(info.frame.width))x\(Int(info.frame.height)) != mapped \(Int(shownWin.width))x\(Int(shownWin.height))" }
                    return ok ? (Highlight.ignoreOcclusion ? [] : above) : nil
                }
                let ok = abs(info.frame.minX - c.win.minX) < 2 && abs(info.frame.minY - c.win.minY) < 2
                    && abs(info.frame.width - c.win.width) < 2 && abs(info.frame.height - c.win.height) < 2
                if !ok { whyNoOrder = "untracked window frame \(info.frame) != mapped \(c.win)" }
                return ok ? (Highlight.ignoreOcclusion ? [] : above) : nil
            }
            if info.pid != me, (d[kCGWindowLayer as String] as? Int) == 0, ((d[kCGWindowAlpha as String] as? Double) ?? 1) > 0.1 { above.append(info.frame) }
        }
        whyNoOrder = "target window not in on-screen list (other Space / minimized / hidden)"
        return nil
    }

    /// The parts of `r` not covered by windows in front of the target.
    private func clip(_ r: CGRect, order: [CGRect]) -> [CGRect] {
        var pieces = [r]
        for o in order where o.intersects(r) {
            pieces = pieces.flatMap { p -> [CGRect] in
                guard p.intersects(o) else { return [p] }
                var out: [CGRect] = []
                if o.minX > p.minX { out.append(CGRect(x: p.minX, y: p.minY, width: o.minX - p.minX, height: p.height)) }
                if o.maxX < p.maxX { out.append(CGRect(x: o.maxX, y: p.minY, width: p.maxX - o.maxX, height: p.height)) }
                let mx = max(p.minX, o.minX), w = min(p.maxX, o.maxX) - mx
                if o.minY > p.minY { out.append(CGRect(x: mx, y: p.minY, width: w, height: o.minY - p.minY)) }
                if o.maxY < p.maxY { out.append(CGRect(x: mx, y: o.maxY, width: w, height: p.maxY - o.maxY)) }
                return out
            }
        }
        return pieces.filter { $0.width > 2 && $0.height > 2 }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = false; p.isReleasedWhenClosed = false
        let v = HighlightView(frame: .zero)
        p.contentView = v
        panel = p; view = v
        return p
    }
}
