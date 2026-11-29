import AppKit
import Combine

/// Word-level reading highlight: click-through panel over the target window with a gliding accent-tinted pill on the
/// current word and a fainter tint under the current sentence's lines (see HighlightView). On by default.
final class Highlight: ObservableObject {
    static let shared = Highlight()
    static let key = "highlightSentence"

    @Published var enabled: Bool = (UserDefaults.standard.object(forKey: Highlight.key) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key); refresh() }
    }

    /// "Dim words already read": veil over read words in the page background colour (see ReadTrail).
    static let dimKey = "dimReadWords"
    @Published var dimRead: Bool = (UserDefaults.standard.object(forKey: Highlight.dimKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(dimRead, forKey: Self.dimKey); refresh() }
    }
    private var trail: [CGRect] = []          // screen rects of words read in earlier sentences of this page
    private var bgColor: NSColor?
    private var bgWindow: CGWindowID = 0

    private struct Ctx {
        let id: Int
        let win: CGRect          // window frame (global, top-left) the rects were captured in
        let windowID: CGWindowID
        let frame: CGRect?       // coarse fallback: source frame of the sentence
        let sentence: String
        let words: [SourceWord]
        let wordStart: Int       // expected index of the sentence's first word in `words` (disambiguates repeated phrases)
        let clip: CGRect?        // visible part of a scrolling page: nothing is drawn outside it (toolbar, status bar)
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
        wordLoc = r.location; refresh()
    }

    /// A sentence started: maps its words to screen rects in the background, then shows them.
    func begin(id: Int, sentence: String, words: [SourceWord], win: CGRect, windowID: CGWindowID, frame: CGRect?, clip: CGRect? = nil, wordStart: Int = 0) {
        if let o = ctx, o.windowID == windowID, o.id != id, let om = o.map {
            var last = om.words.count - 1
            if let loc = wordLoc, let i = om.index(of: loc), i < last - 2 { last = i }
            if last >= 0 { trail += om.words[0...last].flatMap(\.rects); if trail.count > 4000 { trail.removeFirst(trail.count - 4000) } }
        } else if ctx?.windowID != windowID { trail = [] }
        if bgWindow != windowID || bgColor == nil || trail.isEmpty { sampleBackground(windowID) }
        ctx = Ctx(id: id, win: win, windowID: windowID, frame: frame, sentence: sentence, words: words, wordStart: wordStart, clip: clip, map: nil)
        wordLoc = nil
        refresh()
        guard enabled else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let m = WordMapper.build(sentence: sentence, words: words, fallbackFrame: frame, from: wordStart)
            DispatchQueue.main.async {
                guard self.ctx?.id == id else { return }
                let src = m.wordSource.prefix(40).map { $0.map(String.init) ?? "-" }.joined(separator: ",")
                appLog("[\(getpid())] hl align #\(id): wordStart=\(wordStart) of \(words.count) -> source words \(m.span.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "none"); tokens->source \(src)")
                self.ctx?.map = m
                self.view?.setScrollShift(0); self.shiftDy = 0
                self.dropTrail(from: m)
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
    func clear() { ctx = nil; trail = []; bgColor = nil; wordLoc = nil; shiftDy = 0; view?.setScrollShift(0); refresh() }

    // MARK: Following a scrolling page

    private var shiftDy: CGFloat = 0

    /// Screen rect of the word being spoken (from the last mapping; call after `rebuild` when the page has scrolled).
    func currentWordRect() -> CGRect? {
        guard let c = ctx, let m = c.map, let loc = wordLoc, let i = m.index(of: loc) else { return nil }
        return m.words[i].rects.first
    }

    /// While the page scrolls under the overlay: moves everything by `dy` screen points (cumulative since the scroll began) without re-mapping.
    func scrollShift(_ dy: CGFloat) { shiftDy = dy; view?.setScrollShift(dy) }

    /// The page has moved: re-reads the current sentence's word boxes from Accessibility (element frames are live), then drops the temporary shift.
    func rebuild(done: (() -> Void)? = nil) {
        guard let c = ctx, enabled else { done?(); return }
        let id = c.id
        DispatchQueue.global(qos: .userInitiated).async {
            let m = WordMapper.build(sentence: c.sentence, words: c.words, fallbackFrame: c.frame, from: c.wordStart)
            DispatchQueue.main.async {
                if self.ctx?.id == id {
                    if self.shiftDy != 0 { self.trail = self.trail.map { $0.offsetBy(dx: 0, dy: self.shiftDy) } }
                    self.ctx?.map = m; self.shiftDy = 0; self.view?.setScrollShift(0); self.refresh() }
                done?()
            }
        }
    }

    private func refresh() {
        // Between sentences the next word map is built asynchronously: keep what is on screen instead of flickering.
        if enabled, active, let c = ctx, c.map == nil, view?.isShowing == true, windowOrder(c) != nil { return }
        guard enabled, let c = ctx, active || (dimRead && c.map != nil), let primary = NSScreen.screens.first, let order = windowOrder(c) else { hide(); return }
        func visible(_ r: CGRect) -> [CGRect] {
            var p = clip(r, order: order)
            if let cl = c.clip { p = p.map { $0.intersection(cl) }.filter { !$0.isNull && $0.width > 2 && $0.height > 2 } }
            return p
        }
        var sentence = (!active ? [] : c.map?.lines ?? c.frame.map { [$0] } ?? []).filter { $0.width > 4 && $0.height > 4 && c.win.intersects($0) }.flatMap(visible)
        var word: [CGRect] = []
        if let m = c.map, let loc = wordLoc, let i = m.index(of: loc) {
            if active { word = m.words[i].rects.flatMap(visible)
            // A word that could not be placed keeps the pill on the nearest earlier word instead of dropping it.
            if word.isEmpty, let p = (0..<i).reversed().first(where: { !m.words[$0].rects.isEmpty }) { word = m.words[p].rects.flatMap(visible) }
            }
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
        var veil: [CGRect] = []
        if dimRead, let m = c.map {
            var read = trail
            if let loc = wordLoc, let i = m.index(of: loc) { read += m.words[0..<i].flatMap(\.rects) }
            veil = ReadTrail.mergeRuns(read).map { $0.insetBy(dx: -1, dy: -1) }.filter { c.win.intersects($0) }.flatMap(visible)
        }
        guard !sentence.isEmpty || !word.isEmpty || !veil.isEmpty else { hide(); return }
        let p = panel ?? makePanel()
        let f = NSRect(x: c.win.minX, y: primary.frame.height - c.win.maxY, width: c.win.width, height: c.win.height)
        if p.frame != f { p.setFrame(f, display: false) }
        view?.update(sentence: sentence, word: word, veil: veil, veilColor: bgColor, origin: c.win.origin, height: c.win.height)
        hideGen += 1
        if !p.isVisible { p.orderFrontRegardless() }
    }

    /// Reading went back (new page / click earlier): forget trail rects at or after the new sentence's first word.
    private func dropTrail(from m: SentenceMap) {
        guard let f = m.words.first(where: { !$0.rects.isEmpty })?.rects.first else { return }
        trail.removeAll { $0.midY > f.maxY || (abs($0.midY - f.midY) < f.height * 0.5 && $0.minX >= f.minX - 1) }
    }

    private func sampleBackground(_ windowID: CGWindowID) {
        bgWindow = windowID
        Task {
            var r = await ReadTrail.pageBackground(windowID: windowID)
            if r == nil { try? await Task.sleep(nanoseconds: 1_000_000_000); r = await ReadTrail.pageBackground(windowID: windowID) }
            let c = r
            appLog("[\(getpid())] hl bg sample win \(windowID): \(c.map { "\($0.redComponent),\($0.greenComponent),\($0.blueComponent)" } ?? "failed")")
            await MainActor.run { if self.bgWindow == windowID { self.bgColor = c; self.refresh() } }
        }
    }

    private func hide() {
        view?.update(sentence: [], word: [], veil: [], veilColor: nil, origin: .zero, height: 0)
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
    private func windowOrder(_ c: Ctx) -> [CGRect]? {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let me = ProcessInfo.processInfo.processIdentifier
        var above: [CGRect] = []
        for d in list {
            guard let info = Reader.windowInfo(d) else { continue }
            if info.id == c.windowID {
                return abs(info.frame.minX - c.win.minX) < 2 && abs(info.frame.minY - c.win.minY) < 2
                    && abs(info.frame.width - c.win.width) < 2 && abs(info.frame.height - c.win.height) < 2 ? above : nil
            }
            if info.pid != me, (d[kCGWindowLayer as String] as? Int) == 0, ((d[kCGWindowAlpha as String] as? Double) ?? 1) > 0.1 { above.append(info.frame) }
        }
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
