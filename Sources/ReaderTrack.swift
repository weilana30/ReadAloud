import AppKit
import ApplicationServices

/// Event-driven tracking of a scrolling target (Safari / web pages, Preview PDFs): where the page content sits inside its window and where
/// the window sits on screen. Changes are noticed through an AXObserver (moved / resized / scroll-bar value changed) and, as a fallback, a
/// ~40 Hz poll while reading. Every change is delivered on the main thread within the same pass, so the highlight overlay can be shifted by the
/// measured delta at once; exact word boxes are re-read once the movement has settled (~100 ms without change).
final class ScrollTracker {
    static let shared = ScrollTracker()
    static let pollInterval = 0.02
    static let settleDelay = 0.1

    /// `rel`: y of the page content relative to the window's top edge (unchanged by window moves; decreases as the page scrolls down).
    struct Sample: Equatable {
        var rel: CGFloat
        var origin: CGPoint
        var size: CGSize
        var viewport: CGRect       // visible part of the page (global top-left coordinates)
        var at: CFTimeInterval
        static func == (a: Sample, b: Sample) -> Bool { a.rel == b.rel && a.origin == b.origin && a.size == b.size }
    }

    private let lock = NSLock()
    private var _latest: Sample?
    /// Newest measurement (any thread).
    var latest: Sample? { lock.lock(); defer { lock.unlock() }; return _latest }
    private(set) var active = false

    private let queue = DispatchQueue(label: "readaloud.track", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var observer: AXObserver?
    private var positionY: (() -> CGFloat?)?   // Firefox: page position from an anchor element (the web area has no frame)
    private var window: AXUIElement?, web: AXUIElement?, area: AXUIElement?
    private var viewportEl: AXUIElement?   // chat: the transcript scroller, instead of the web area's scroll area
    private var windowID: CGWindowID = 0
    private var vpRel = CGRect.zero
    private var lastSize = CGSize.zero
    private var gen = 0
    private var settleWork: DispatchWorkItem?
    private var observerHits = 0, pollHits = 0
    // Burst bookkeeping (main thread), for the `track:` log.
    private var burstStart: CFTimeInterval = 0, burstDy: CGFloat = 0, burstDx: CGFloat = 0, burstDy2: CGFloat = 0, burstN = 0, burstMaxLat = 0.0, burstSrc = ""
    private var prevMain: Sample?

    /// Called on the main thread for every change: (new sample, previous sample, "poll" / "observer").
    var onChange: ((Sample, Sample?, String) -> Void)?
    /// Called on the main thread ~100 ms after the last change.
    var onSettled: ((Sample) -> Void)?

    // MARK: Start / stop

    func start(pid: pid_t, windowID: CGWindowID, window: AXUIElement, web: AXUIElement, bar: AXUIElement?, position: (() -> CGFloat?)? = nil, viewportEl: AXUIElement? = nil) {
        stop()
        self.viewportEl = viewportEl
        self.positionY = position
        self.window = window; self.web = web; self.windowID = windowID
        area = AXTextSource.attr(web, kAXParentAttribute).map { $0 as! AXUIElement }
        active = true; gen += 1; observerHits = 0; pollHits = 0; prevMain = nil
        let g = gen
        queue.async {
            self.lastSize = .zero
            if let s = self.measure() { self.publish(s, source: "start", g: g, silent: true) }
        }
        installObserver(pid: pid, window: window, bar: bar)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + ScrollTracker.pollInterval, repeating: ScrollTracker.pollInterval, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick(source: "poll", g: g) }
        t.resume(); timer = t
        trackLog("started (pid \(pid), window \(windowID), scroll bar \(bar == nil ? "none" : "yes"), poll \(Int(1 / ScrollTracker.pollInterval)) Hz)")
    }

    func stop() {
        guard active else { return }
        active = false; gen += 1
        timer?.cancel(); timer = nil
        settleWork?.cancel(); settleWork = nil
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode); observer = nil }
        window = nil; web = nil; area = nil
        lock.lock(); _latest = nil; lock.unlock()
        prevMain = nil
        trackLog("stopped (changes noticed first by observer \(observerHits), by poll \(pollHits))")
    }

    // MARK: AXObserver

    private func installObserver(pid: pid_t, window: AXUIElement, bar: AXUIElement?) {
        var o: AXObserver?
        let cb: AXObserverCallback = { _, _, _, _ in ScrollTracker.shared.kick() }
        guard AXObserverCreate(pid, cb, &o) == .success, let o else { trackLog("AXObserver unavailable (poll only)"); return }
        var ok: [String] = []
        func add(_ el: AXUIElement, _ n: String, _ label: String) { if AXObserverAddNotification(o, el, n as CFString, nil) == .success { ok.append(label) } }
        add(window, kAXMovedNotification, "window moved")
        add(window, kAXResizedNotification, "window resized")
        add(AXUIElementCreateApplication(pid), kAXWindowMovedNotification, "app window-moved")
        add(AXUIElementCreateApplication(pid), kAXWindowResizedNotification, "app window-resized")
        if let bar { add(bar, kAXValueChangedNotification, "scroll bar value") }
        if let w = web { add(w, kAXMovedNotification, "page moved") }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
        observer = o
        trackLog("AXObserver notifications: \(ok.joined(separator: ", "))")
    }

    /// An AX notification arrived (main thread): sample right away instead of waiting for the next poll.
    fileprivate func kick() {
        let g = gen
        queue.async { self.tick(source: "observer", g: g) }
    }

    // MARK: Sampling (tracker queue)

    private func tick(source: String, g: Int) {
        guard g == gen, active, let s = measure() else { return }
        if let l = latest, l == s { return }
        publish(s, source: source, g: g, silent: false)
    }

    private static func position(_ el: AXUIElement) -> CGPoint? {
        guard let v = AXTextSource.attr(el, kAXPositionAttribute) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    /// Window origin and page position, read twice around the page so that a window move in between does not look like a scroll.
    private func measure() -> Sample? {
        guard let window, let web else { return nil }
        guard let w0 = ScrollTracker.position(window), let wp = positionY.map({ f in f().map { CGPoint(x: 0, y: $0) } }) ?? ScrollTracker.position(web), let w1 = ScrollTracker.position(window) else { return nil }
        let origin = CGPoint(x: (w0.x + w1.x) / 2, y: (w0.y + w1.y) / 2)
        var size = lastSize
        if let l = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]], let f = l.compactMap(Reader.windowInfo).first?.frame { size = f.size }
        if size != lastSize || vpRel == .zero {
            lastSize = size
            if let a = viewportEl ?? area, let f = AXTextSource.frame(of: a) { vpRel = CGRect(x: f.minX - origin.x, y: f.minY - origin.y, width: f.width, height: f.height) }
        }
        return Sample(rel: wp.y - origin.y, origin: origin, size: size,
                      viewport: vpRel.offsetBy(dx: origin.x, dy: origin.y), at: CACurrentMediaTime())
    }

    private func publish(_ s: Sample, source: String, g: Int, silent: Bool) {
        lock.lock(); _latest = s; lock.unlock()
        DispatchQueue.main.async { [self] in
            guard g == gen, active else { return }
            let prev = prevMain; prevMain = s
            guard !silent, let prev else { return }
            note(s, prev, source)
            onChange?(s, prev, source)
            settleWork?.cancel()
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.active, g == self.gen else { return }
                self.logBurst()
                self.onSettled?(self.prevMain ?? s)
            }
            settleWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + ScrollTracker.settleDelay, execute: w)
        }
    }

    // MARK: Logging

    private func note(_ s: Sample, _ p: Sample, _ source: String) {
        let now = CACurrentMediaTime()
        let lat = now - s.at
        if burstN == 0 {
            burstStart = now; burstDy = 0; burstDx = 0; burstDy2 = 0; burstMaxLat = 0; burstSrc = source
            if source == "observer" { observerHits += 1 } else { pollHits += 1 }
        }
        burstN += 1
        burstDy += s.rel - p.rel; burstDx += s.origin.x - p.origin.x; burstDy2 += s.origin.y - p.origin.y
        burstMaxLat = max(burstMaxLat, lat)
    }

    private func logBurst() {
        guard burstN > 0 else { return }
        var what: [String] = []
        if abs(burstDy) >= 0.5 { what.append("scroll \(String(format: "%+.1f", burstDy)) pt") }
        if abs(burstDx) >= 0.5 || abs(burstDy2) >= 0.5 { what.append("window \(String(format: "%+.1f", burstDx)),\(String(format: "%+.1f", burstDy2)) pt") }
        if let s = prevMain, let w = Optional(s.size), lastLoggedSize != w { if lastLoggedSize != nil { what.append("resized to \(Int(w.width))x\(Int(w.height))") }; lastLoggedSize = w }
        trackLog("\(what.isEmpty ? "change" : what.joined(separator: ", ")) in \(burstN) updates over \(Int((CACurrentMediaTime() - burstStart) * 1000)) ms (first seen by \(burstSrc), sample→overlay latency max \(String(format: "%.1f", burstMaxLat * 1000)) ms)")
        burstN = 0
    }
    private var lastLoggedSize: CGSize?
}

/// `track:` log line (with the process id: several instances may share the log file).
func trackLog(_ m: String) { appLog("[\(getpid())] track: \(m)") }
