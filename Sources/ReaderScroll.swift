import AppKit
import ApplicationServices

/// State of "follow along" reading of a scrolling web page (teleprompter style): the page is scrolled smoothly so the line being read stays
/// about a third of the way down the visible area. The page's position is the y of its AXWebArea, which lets our own scrolls be told apart
/// from the user's: after each scroll we know what we posted, and any other movement of the page is the user's.
final class FollowState {
    static let targetFraction: CGFloat = 0.33      // where the spoken line sits in the visible area
    static let hz = 60.0                           // scroll-event rate while an adjustment is animated
    static let minDuration = 0.25, maxDuration = 0.4   // one adjustment (longer only for big jumps such as a paragraph skip)
    static let userTolerance: CGFloat = 6          // page movement (pt) with no scroll of ours in flight that counts as the user's
    /// Wheel delta sign that scrolls the page down (content moves up): negative.
    static let wheelSign: Int32 = -1

    var web: AXUIElement?
    var viewport = CGRect.zero
    var limitY: CGFloat?         // page position at which a downward scroll achieved nothing (end of the page): no point in trying again there
    var baseY: CGFloat?          // y of the web area at the last time the page was known to be where we left it
    var busy = false             // a check or an adjustment is in flight
    var scale: CGFloat = 1       // page points moved per scroll-event pixel (measured on the first adjustment)
    var calibrated = false
    var bar: AXUIElement?        // the page's vertical scroll bar (AX), when it has one
    var axWorks = true           // setting the scroll bar's value works; falls back to scroll-wheel events once it does not
    var cancelled = false        // tells a running adjustment to stop (user moved, new read)
    let queue = DispatchQueue(label: "readaloud.follow-scroll", qos: .userInteractive)

    func stop() { cancelled = true; busy = false; baseY = nil; limitY = nil }
    func reset() { stop(); web = nil; bar = nil; viewport = .zero }
}

extension Reader {
    /// Fetches the next part of the page (follow mode): everything after the last paragraph already queued; no text is repeated or skipped.
    func prefetchFollow(_ why: String) {
        guard let t0 = target, !fetching, !ended else { return }
        fetching = true; turnAt = Date()
        let g = gen, last = followLast
        Task.detached {
            guard let t = Reader.currentWindow(t0) else { DispatchQueue.main.async { self.windowGone() }; return }
            let c = await Reader.fetchChunk(t, followAfter: last)
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                self.fetching = false
                appLog("follow: fetching more text (\(why)): \(c.map { "\($0.paras.count) paragraphs" } ?? "none: \(Reader.fetchIssue)") in \(Int(Date().timeIntervalSince(self.turnAt) * 1000)) ms")
                self.append(c, path: "follow")
            }
        }
    }

    /// Runs every tick while following a page: spots the user scrolling, and keeps the spoken line at the target height.
    func followStep(_ t: ReadTarget) {
        guard let web = fs.web, !fs.busy, !moving else { return }
        fs.busy = true
        let g = gen, base = fs.baseY, allow = autoTurnPages && !holding, vp0 = fs.viewport
        let word = Highlight.shared.currentWordRect()
        Task.detached {
            let y = AXWebContent.webY(web), vp = AXWebContent.viewport(web: web)
            DispatchQueue.main.async {
                self.fs.busy = false
                guard g == self.gen, !self.moving else { return }
                guard let y else { return }   // page unreadable for the moment (navigating?)
                let vp = vp ?? vp0
                self.fs.viewport = vp
                guard let base else { self.fs.baseY = y; return }
                if abs(y - base) > FollowState.userTolerance {
                    appLog("user scrolled the page by \(Int(y - base)) pt (not ours)")
                    self.userMoved(t); return
                }
                guard allow, let w = word, vp.height > 100 else { return }
                let target = vp.minY + FollowState.targetFraction * vp.height
                let err = w.midY - target
                let thr = max(w.height * 0.6, 0.025 * vp.height)
                guard err > thr || w.maxY < vp.minY + 2 else { return }
                if err > 0, let l = self.fs.limitY, abs(y - l) < 2 { return }   // already at the end of the page   // below the target line, or scrolled off the top (paragraph skip back)
                appLog("follow: line at \(Int((w.midY - vp.minY) / vp.height * 100))% of the page, scrolling \(Int(err)) pt")
                self.scrollPage(by: err, in: vp, pid: t.pid, windowID: t.windowID, base: y)
            }
        }
    }

    /// Eased, ~60 Hz adjustment (≤ ~0.4 s) of the page position; focus is not touched. The page's own vertical scroll bar is driven through
    /// Accessibility when it has one (posted scroll-wheel events are ignored by Safari for background pids); otherwise small pixel scroll-wheel
    /// events are posted to the target process.
    private func scrollPage(by px: CGFloat, in vp: CGRect, pid: pid_t, windowID: CGWindowID, base: CGFloat) {
        guard let web = fs.web else { return }
        fs.busy = true
        let g = gen, scale = fs.scale
        let dur = min(0.6, max(FollowState.minDuration, FollowState.minDuration + Double(abs(px)) / 2000))
        let steps = max(2, Int(dur * FollowState.hz))
        let at = CGPoint(x: vp.midX, y: vp.midY)
        if fs.bar == nil { fs.bar = AXWebContent.verticalScrollBar(web: web) }
        let bar = fs.axWorks ? fs.bar : nil
        let range = (AXTextSource.frame(of: web)?.height ?? 0) - vp.height
        let started = Date()
        fs.cancelled = false
        fs.queue.async {
            var sent: CGFloat = 0      // cumulative points the page was asked to move down
            var via = "events"
            var startValue: Double?
            if let bar, range > 1, let v = AXTextSource.attr(bar, kAXValueAttribute) as? Double { startValue = v }
            for i in 1...steps {
                if self.fs.cancelled { return }
                Thread.sleep(until: started.addingTimeInterval(dur * Double(i) / Double(steps)))
                let f = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(steps))     // ease in-out
                let want = px * CGFloat(f)
                if let bar, let v0 = startValue, self.fs.axWorks {
                    let v = min(1, max(0, v0 + Double(want / range)))
                    if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: v)) == .success { sent = want; via = "AX scroll bar"; DispatchQueue.main.async { Highlight.shared.scrollShift(-want) }; continue }
                    self.fs.axWorks = false
                }
                let d = ((want - sent) / scale).rounded()
                if d != 0 { Reader.postScroll(Int32(d) * FollowState.wheelSign, at: at, pid: pid, windowID: windowID); sent += d * scale }
                DispatchQueue.main.async { Highlight.shared.scrollShift(-sent) }
            }
            // Let the page finish its own scroll animation: wait until its position holds still.
            let expected = -sent
            var y = AXWebContent.webY(web) ?? base, same = 0
            let end = Date().addingTimeInterval(0.6)
            Thread.sleep(forTimeInterval: 0.1)
            while same < 2, Date() < end {
                Thread.sleep(forTimeInterval: 0.05)
                let n = AXWebContent.webY(web) ?? y
                if abs(n - y) < 0.5 { same += 1 } else { same = 0 }
                y = n
            }
            let fy = y, fsent = sent, fvia = via
            DispatchQueue.main.async { self.scrollDone(t0: started, g: g, y: fy, base: base, expected: expected, sent: fsent, steps: steps, via: fvia) }
        }
    }

    private func scrollDone(t0: Date, g: Int, y: CGFloat, base: CGFloat, expected: CGFloat, sent: CGFloat, steps: Int, via: String) {
        guard g == gen, let t = target else { return }
        let actual = y - base
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        // Calibrate once: page points per event pixel.
        if via == "events", !fs.calibrated, abs(sent) >= 30, actual * expected > 0 {
            fs.scale = min(5, max(0.2, abs(actual / sent) * fs.scale)); fs.calibrated = true
            appLog("follow: scroll calibrated, \(String(format: "%.2f", fs.scale)) pt per event pixel")
        } else {
            let tol = max(30, 0.35 * abs(expected))
            let ours = abs(actual - expected) <= tol || (actual * expected >= 0 && abs(actual) <= abs(expected))   // short of the goal = end of the page
            if !ours {
                appLog("user scrolled while we scrolled: moved \(Int(actual)) pt, expected \(Int(expected)) pt")
                fs.busy = false; userMoved(t); return
            }
        }
        if abs(actual) < 3, abs(expected) > 10 { fs.limitY = y; appLog("follow: page cannot scroll further (end of the page); the line stays where it is") }
        else if fs.limitY != nil, abs(actual) >= 3 { fs.limitY = nil }
        appLog("follow: scrolled \(Int(actual)) pt (asked \(Int(expected))) in \(ms) ms, \(steps) steps via \(via)")
        fs.baseY = y
        Highlight.shared.rebuild { [weak self] in self?.fs.busy = false }
    }

    static func postScroll(_ dy: Int32, at p: CGPoint, pid: pid_t, windowID: CGWindowID = 0) {
        let units: CGScrollEventUnit = ProcessInfo.processInfo.environment["RA_SCROLL_UNITS"] == "line" ? .line : .pixel
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
        e.location = p
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        let f = ProcessInfo.processInfo.environment["RA_SCROLL_FIELDS"] ?? ""
        if f.contains("win"), windowID != 0 {
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowID))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowID))
        }
        if f.contains("phase") { e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2) }
        switch ProcessInfo.processInfo.environment["RA_SCROLL_MODE"] ?? "pid" {
        case "hid": e.post(tap: .cghidEventTap)
        case "session": e.post(tap: .cgSessionEventTap)
        case "annotated": e.post(tap: .cgAnnotatedSessionEventTap)
        default: e.postToPid(pid)
        }
    }
}
