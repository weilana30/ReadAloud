import AppKit
import Combine

/// Optional highlight: a click-through transparent panel tinting the current sentence's source frame. Off by default.
final class Highlight: ObservableObject {
    static let shared = Highlight()
    static let key = "highlightSentence"

    @Published var enabled = UserDefaults.standard.bool(forKey: Highlight.key) {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key); refresh() }
    }
    private var frame: CGRect?            // global screen coords, top-left origin (AX / OCR-mapped)
    private var active = false
    private var panel: NSPanel?
    private var bag = Set<AnyCancellable>()

    /// Follows the speaker: visible only while speaking and not paused.
    func attach(speaker: Speaker) {
        Publishers.CombineLatest(speaker.$isSpeaking, speaker.$isPaused)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sp, pa in self?.active = sp && !pa; self?.refresh() }
            .store(in: &bag)
    }

    /// nil hides the overlay (unknown frame, stopped).
    func set(frame: CGRect?) { self.frame = frame; refresh() }

    private func refresh() {
        guard enabled, active, let f = frame, f.width > 4, f.height > 4, let primary = NSScreen.screens.first else { hide(); return }
        let r = NSRect(x: f.minX, y: primary.frame.height - f.maxY, width: f.width, height: f.height).insetBy(dx: -4, dy: -3)
        let p = panel ?? makePanel()
        p.setFrame(r, display: true)
        if !p.isVisible { p.alphaValue = 0; p.orderFrontRegardless() }
        fade(p, to: 1)
    }

    private func hide() {
        guard let p = panel, p.isVisible else { return }
        fade(p, to: 0) { [weak p] in if p?.alphaValue == 0 { p?.orderOut(nil) } }
    }

    private func fade(_ p: NSPanel, to a: CGFloat, done: (() -> Void)? = nil) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ $0.duration = reduce ? 0 : 0.2; p.animator().alphaValue = a }, completionHandler: done)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = false; p.isReleasedWhenClosed = false
        p.contentView = TintView()
        panel = p
        return p
    }
}

private final class TintView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
        path.fill()
    }
}
