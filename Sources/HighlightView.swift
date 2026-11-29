import AppKit

/// Layer-backed overlay content: a capsule that glides (spring) between words, plus a faint tint under the sentence.
/// All motion is Core Animation, so it stays smooth at the display's full refresh rate.
final class HighlightView: NSView {
    private let pill = CALayer()
    private var sentenceLayers: [CALayer] = []
    private var sentenceKey: [CGRect] = []
    private var pillShown = false
    private var target = CGRect.zero          // pill frame (view coords) the model layer currently has
    private var lastChange = CACurrentMediaTime()
    private var avgInterval: CFTimeInterval = 1
    private var pillFill = CGColor.clear, pillStroke = CGColor.clear, sentenceFill = CGColor.clear
    private var observer: NSObjectProtocol?

    private var veilLayers: [CALayer] = []
    private var veilKey: [CGRect] = []
    private var veilColor: CGColor?

    var isShowing: Bool { pillShown || !sentenceLayers.isEmpty || !veilLayers.isEmpty }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear
        pill.opacity = 0; pill.borderWidth = 0.75; pill.zPosition = 1
        layer?.addSublayer(pill)
        recolor()
        observer = NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.recolor() }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); recolor() }

    /// Re-resolves the dynamic accent colour for the current appearance.
    private func recolor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let a = NSColor.controlAccentColor
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            pillFill = a.withAlphaComponent(dark ? 0.30 : 0.22).cgColor
            pillStroke = a.withAlphaComponent(dark ? 0.70 : 0.55).cgColor
            sentenceFill = a.withAlphaComponent(dark ? 0.20 : 0.12).cgColor
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        pill.backgroundColor = pillFill; pill.borderColor = pillStroke
        for l in sentenceLayers { l.backgroundColor = sentenceFill }
        CATransaction.commit()
    }

    /// Temporary vertical offset (screen points, + = down) of everything drawn, used while the page scrolls under the overlay.
    func setScrollShift(_ dy: CGFloat) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.sublayerTransform = dy == 0 ? CATransform3DIdentity : CATransform3DMakeTranslation(0, -dy, 0)
        CATransaction.commit()
    }

    func update(sentence: [CGRect], word: [CGRect], veil: [CGRect] = [], veilColor vc: NSColor? = nil, origin: CGPoint, height: CGFloat) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func local(_ r: CGRect) -> CGRect { CGRect(x: r.minX - origin.x, y: height - (r.maxY - origin.y), width: r.width, height: r.height) }
        let s = sentence.map { local($0).insetBy(dx: -3, dy: -2) }
        if s != sentenceKey { setSentence(s); sentenceKey = s }
        setVeil(veil.map(local), color: vc, reduce: reduce)
        if let w = word.first { movePill(to: local(w).insetBy(dx: -5, dy: 2), reduce: reduce) } else { hidePill(reduce: reduce) }
    }

    // MARK: Read trail veil

    /// Page-background-coloured veil (~45%) over already-read words; grows by animating frames (instant with Reduce Motion).
    private func setVeil(_ rects: [CGRect], color: NSColor?, reduce: Bool) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let base = color ?? (dark ? NSColor.black : NSColor.white)
        let cg = base.withAlphaComponent(0.45).cgColor
        if rects == veilKey && veilColor == cg { return }
        veilKey = rects; veilColor = cg
        while veilLayers.count > rects.count { veilLayers.removeLast().removeFromSuperlayer() }
        for (i, r) in rects.enumerated() {
            if i < veilLayers.count {
                let l = veilLayers[i]
                CATransaction.begin()
                if reduce { CATransaction.setDisableActions(true) } else { CATransaction.setAnimationDuration(0.15) }
                l.frame = r; l.backgroundColor = cg
                CATransaction.commit()
            } else {
                let l = CALayer()
                l.cornerRadius = 2; l.zPosition = -1
                CATransaction.begin(); CATransaction.setDisableActions(true)
                l.frame = r; l.backgroundColor = cg; l.opacity = 0
                layer?.addSublayer(l)
                CATransaction.commit()
                fade(l, to: 1, duration: reduce ? 0.01 : 0.15)
                veilLayers.append(l)
            }
        }
    }

    // MARK: Sentence tint

    private func setSentence(_ rects: [CGRect]) {
        for l in sentenceLayers { fade(l, to: 0, duration: 0.2, remove: true) }
        sentenceLayers = rects.map { r in
            let l = CALayer()
            l.cornerRadius = 4; l.backgroundColor = sentenceFill; l.opacity = 0
            CATransaction.begin(); CATransaction.setDisableActions(true)
            l.frame = r; layer?.addSublayer(l)
            CATransaction.commit()
            fade(l, to: 1, duration: 0.2)
            return l
        }
    }

    // MARK: Pill

    private func place(_ l: CALayer, _ f: CGRect) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        l.bounds = CGRect(origin: .zero, size: f.size)
        l.position = CGPoint(x: f.midX, y: f.midY)
        l.cornerRadius = f.height / 2
        CATransaction.commit()
    }

    private func movePill(to t: CGRect, reduce: Bool) {
        if !pillShown {
            pillShown = true; target = t
            pill.removeAllAnimations()
            place(pill, t)
            fade(pill, to: 1, duration: reduce ? 0.15 : 0.2)
            if !reduce { scale(pill, from: 0.95, to: 1, duration: 0.2) }
            lastChange = CACurrentMediaTime(); avgInterval = 1
            return
        }
        if abs(t.minX - target.minX) < 0.5, abs(t.midY - target.midY) < 0.5, abs(t.width - target.width) < 0.5 { return }
        let now = CACurrentMediaTime()
        avgInterval = 0.5 * avgInterval + 0.5 * min(now - lastChange, 2)
        lastChange = now
        let pres = pill.presentation() ?? pill
        let fromB = pres.bounds, fromP = pres.position, fromR = pres.cornerRadius, fromO = pres.opacity
        let lineChange = abs(t.midY - target.midY) > t.height * 0.5
        target = t
        pill.removeAllAnimations()

        if lineChange || reduce {
            // Fade out at the old spot, fade in (and settle from slightly smaller) at the new word.
            let ghost = CALayer()
            ghost.backgroundColor = pillFill; ghost.borderColor = pillStroke; ghost.borderWidth = pill.borderWidth
            ghost.zPosition = 1; ghost.opacity = fromO
            CATransaction.begin(); CATransaction.setDisableActions(true)
            ghost.bounds = fromB; ghost.position = fromP; ghost.cornerRadius = fromR
            layer?.addSublayer(ghost)
            CATransaction.commit()
            fade(ghost, to: 0, duration: 0.12, remove: true)
            if !reduce { scale(ghost, from: 1, to: 0.96, duration: 0.12) }
            place(pill, t)
            pill.opacity = 1
            fade(pill, to: 1, from: 0, duration: reduce ? 0.12 : 0.18)
            if !reduce { scale(pill, from: 0.92, to: 1, duration: 0.2) }
            return
        }

        // Same line: position and width glide together on one spring. Faster word changes get a snappier spring.
        place(pill, t)
        let response = avgInterval < 0.4 ? 0.18 : 0.3
        add(pill, "bounds", NSValue(rect: fromB), NSValue(rect: pill.bounds), response)
        add(pill, "position", NSValue(point: fromP), NSValue(point: pill.position), response)
        add(pill, "cornerRadius", fromR, pill.cornerRadius, response)
    }

    private func hidePill(reduce: Bool) {
        guard pillShown else { return }
        pillShown = false
        fade(pill, to: 0, duration: 0.15)
        if !reduce { scale(pill, from: 1, to: 0.97, duration: 0.15) }
    }

    // MARK: Animation helpers

    /// Spring equivalent to SwiftUI `.spring(response:dampingFraction: 0.75)` (unit mass).
    private func add(_ l: CALayer, _ key: String, _ from: Any, _ to: Any, _ response: Double) {
        let w = 2 * Double.pi / response
        let a = CASpringAnimation(keyPath: key)
        a.mass = 1; a.stiffness = w * w; a.damping = 2 * 0.75 * w; a.initialVelocity = 0
        a.fromValue = from; a.toValue = to; a.duration = a.settlingDuration
        l.add(a, forKey: "glide-" + key)
    }

    private func fade(_ l: CALayer, to v: Float, from: Float? = nil, duration: CFTimeInterval, remove: Bool = false) {
        let start = from ?? l.presentation()?.opacity ?? l.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if remove { CATransaction.setCompletionBlock { l.removeFromSuperlayer() } }
        l.opacity = v
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = start; a.toValue = v; a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        l.add(a, forKey: "fade")
        CATransaction.commit()
    }

    private func scale(_ l: CALayer, from: CGFloat, to: CGFloat, duration: CFTimeInterval) {
        let a = CABasicAnimation(keyPath: "transform.scale")
        a.fromValue = from; a.toValue = to; a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        l.add(a, forKey: "scale")
    }
}
