import AppKit
import Combine

/// Word-level reading highlight: click-through panel over the target window with a soft box on the current word
/// and a fainter one under the current sentence's lines. On by default.
final class Highlight: ObservableObject {
    static let shared = Highlight()
    static let key = "highlightSentence"

    @Published var enabled: Bool = (UserDefaults.standard.object(forKey: Highlight.key) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key); refresh() }
    }

    private struct Ctx {
        let id: Int
        let win: CGRect          // window frame (global, top-left) the rects were captured in
        let windowID: CGWindowID
        let frame: CGRect?       // coarse fallback: source frame of the sentence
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

    /// Follows the speaker: visible only while speaking and not paused; moves with each spoken word.
    func attach(speaker: Speaker) {
        Publishers.CombineLatest(speaker.$isSpeaking, speaker.$isPaused)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sp, pa in self?.active = sp && !pa; self?.refresh() }
            .store(in: &bag)
        speaker.onWord = { [weak self] r in self?.wordLoc = r.location; self?.refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in if self?.ctx != nil { self?.refresh() } }
    }

    /// A sentence started: maps its words to screen rects in the background, then shows them.
    func begin(id: Int, sentence: String, words: [SourceWord], win: CGRect, windowID: CGWindowID, frame: CGRect?) {
        ctx = Ctx(id: id, win: win, windowID: windowID, frame: frame, map: nil)
        wordLoc = nil
        refresh()
        guard enabled else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let m = WordMapper.build(sentence: sentence, words: words, fallbackFrame: frame)
            DispatchQueue.main.async {
                guard self.ctx?.id == id else { return }
                self.ctx?.map = m
                appLog("hl map #\(id): \(m.exactCount)/\(m.words.count) words with exact boxes")
                self.refresh()
            }
        }
    }

    /// Hides the overlay until the next sentence starts (stopped, page turning, content moved).
    func clear() { ctx = nil; wordLoc = nil; refresh() }

    private func refresh() {
        guard enabled, active, let c = ctx, let primary = NSScreen.screens.first, let order = windowOrder(c) else { hide(); return }
        func visible(_ r: CGRect) -> [CGRect] { clip(r, order: order) }
        var sentence = (c.map?.lines ?? c.frame.map { [$0] } ?? []).filter { $0.width > 4 && $0.height > 4 && c.win.intersects($0) }.flatMap(visible)
        var word: [CGRect] = []
        if let m = c.map, let loc = wordLoc, let i = m.index(of: loc) {
            word = m.words[i].rects.flatMap(visible)
            let key = "\(c.id):\(i)"
            if key != lastLogged {
                lastLogged = key
                let r = m.words[i].rects.first.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "none"
                appLog("hl word '\(m.words[i].text)' rect=\(r)")
            }
        }
        if c.map == nil { sentence = [] }   // don't flash a coarse box while the word map is still being computed
        guard !sentence.isEmpty || !word.isEmpty else { hide(); return }
        let p = panel ?? makePanel()
        let f = NSRect(x: c.win.minX, y: primary.frame.height - c.win.maxY, width: c.win.width, height: c.win.height)
        if p.frame != f { p.setFrame(f, display: false) }
        view?.update(sentence: sentence, word: word, origin: c.win.origin, height: c.win.height)
        if !p.isVisible { p.orderFrontRegardless() }
    }

    private func hide() {
        view?.update(sentence: [], word: [], origin: .zero, height: 0)
        if let p = panel, p.isVisible { p.orderOut(nil) }
    }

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

/// Layer-based drawing so the word box can glide (<= 0.12 s, instant with Reduce Motion).
private final class HighlightView: NSView {
    private var sentenceLayers: [CALayer] = []
    private var wordLayers: [CALayer] = []

    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.backgroundColor = .clear }
    required init?(coder: NSCoder) { fatalError() }

    func update(sentence: [CGRect], word: [CGRect], origin: CGPoint, height: CGFloat) {
        let accent = NSColor.controlAccentColor
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func local(_ r: CGRect, _ dx: CGFloat, _ dy: CGFloat) -> CGRect {
            CGRect(x: r.minX - origin.x, y: height - (r.maxY - origin.y), width: r.width, height: r.height).insetBy(dx: dx, dy: dy)
        }
        sync(&sentenceLayers, count: sentence.count, color: accent.withAlphaComponent(0.10), radius: 4)
        sync(&wordLayers, count: word.count, color: accent.withAlphaComponent(0.30), radius: 3)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (l, r) in zip(sentenceLayers, sentence) { l.frame = local(r, -3, -2) }
        CATransaction.commit()
        CATransaction.begin()
        CATransaction.setAnimationDuration(reduce ? 0 : 0.1)
        if reduce { CATransaction.setDisableActions(true) }
        for (l, r) in zip(wordLayers, word) {
            let f = local(r, -2, -1.5)
            if l.isHidden || l.frame == .zero { CATransaction.setDisableActions(true); l.frame = f; CATransaction.setDisableActions(reduce) }
            else { l.frame = f }
        }
        CATransaction.commit()
    }

    private func sync(_ ls: inout [CALayer], count: Int, color: NSColor, radius: CGFloat) {
        while ls.count < count {
            let l = CALayer(); l.cornerRadius = radius; l.frame = .zero; layer?.addSublayer(l); ls.append(l)
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, l) in ls.enumerated() {
            l.isHidden = i >= count
            if i >= count { l.frame = .zero }
            l.backgroundColor = color.cgColor
        }
        CATransaction.commit()
    }
}
