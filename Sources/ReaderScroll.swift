import AppKit
import ApplicationServices

/// State of "follow along" reading of a scrolling document (Safari / web pages, Preview PDFs): the page is scrolled continuously and smoothly so
/// the line being read stays about a third of the way down the visible area. The page's position and the window's position are tracked by
/// ScrollTracker (events + poll); our own scrolling is told apart from the user's by what we commanded.
final class FollowState {
    static let targetFraction: CGFloat = 0.33      // where the spoken line sits in the visible area
    static let hz = 60.0                           // controller rate
    static let gain: CGFloat = 0.10                // share of the remaining distance covered per frame
    static let maxStep: CGFloat = 45               // pt per frame (return trips, paragraph skips)
    static let accel: CGFloat = 3                  // pt per frame per frame: eased start
    static let returnAfter = 2.5                   // s without user scrolling before the view is brought back to the line
    static let jumpAfter = 6.0                     // s of continued user scrolling with the line out of view before reading jumps to the visible text
    /// Wheel delta sign that scrolls the page down (content moves up): negative.
    static let wheelSign: Int32 = -1

    var web: AXUIElement?
    var viewport = CGRect.zero
    var chatKeys = 0, chatRel0: CGFloat = 0, chatKeysFailed = false, chatNudgeAt: CFTimeInterval = 0   // chat transcripts: arrow-key bookkeeping
    var clipEl: AXUIElement?     // chat: the transcript scroller (visible rectangle)
    var bar: AXUIElement?        // the page's vertical scroll bar (AX), when it has one
    var axWorks = true           // setting the scroll bar's value works; falls back to scroll-wheel events once it does not
    var timer: Timer?
    var probe: Timer?
    var lastErr: CGFloat = 0
    var noWordSince: CFTimeInterval?

    // Main thread: user / own bookkeeping.
    var userAt: CFTimeInterval = -100       // last movement that was not ours
    var awayAt: CFTimeInterval?             // the line left the visible area while the user was scrolling
    var returning = false                   // bringing the line back into view (two-sided)
    var vel: CGFloat = 0                    // scroll speed of the last frame (pt / frame, + = down)
    var acc: CGFloat = 0                    // scroll not yet commanded (below the command quantum)
    var logSettle = false                   // the next settle follows a user / window event: log the alignment

    // Shared with the pump (lock): what we commanded.
    let lock = NSLock()
    var wantRel: CGFloat = 0                // page position (ScrollTracker.Sample.rel) we are driving to
    var ownRel: CGFloat = 0                 // ... the part of it the scroll bar can reach
    var burstStartRel: CGFloat = 0
    var lastSetAt: CFTimeInterval = -100
    var burst = false                       // our scrolling is in progress (a command within the last 0.8 s)
    var pumping = false
    var anchorStale = true                  // the scroll-bar / page position pair must be re-read before the next command
    var anchorV = 0.0, anchorRel: CGFloat = 0, range: CGFloat = 1
    var commands = 0
    var lastSetV: Double?
    let queue = DispatchQueue(label: "readaloud.follow-scroll", qos: .userInteractive)

    func stop() {
        lock.lock(); burst = false; anchorStale = true; commands = 0; lastSetV = nil; lock.unlock()
        acc = 0; vel = 0; returning = false; awayAt = nil
    }
    func reset() {
        stop(); timer?.invalidate(); timer = nil; probe?.invalidate(); probe = nil; ScrollTracker.shared.stop()
        ScrollTracker.shared.onChange = nil; ScrollTracker.shared.onSettled = nil
        web = nil; bar = nil; clipEl = nil; chatKeys = 0; chatKeysFailed = false; viewport = .zero; userAt = -100; axWorks = true
    }
}

extension Reader {
    /// Fetches the next part of the page (follow mode): everything after the last paragraph already queued; no text is repeated or skipped.
    func prefetchFollow(_ why: String) {
        guard let t0 = target, !fetching, !ended else { return }
        fetching = true; turnAt = Date()
        let g = gen, last = followLast
        PDFText.advance = PDFText.active   // a PDF read from its file continues after the last queued line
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

    // MARK: Tracking

    /// Starts the tracker (AXObserver + poll) and the follow controller for the page just loaded. Called from `begin` in follow mode.
    func startFollowTracking(_ t: ReadTarget) {
        guard followMode, let web = fs.web else { return }
        let app = AXUIElementCreateApplication(t.pid)
        guard let win = AXTextSource.findWindow(app: app, title: t.title, frame: t.frame) else { trackLog("no window to track"); return }
        if fs.bar == nil { fs.bar = AXWebContent.verticalScrollBar(web: web) }
        let tr = ScrollTracker.shared
        tr.onChange = { [weak self] s, prev, _ in if let prev { self?.trackChanged(s, prev) } }
        tr.onSettled = { [weak self] s in self?.trackSettled(s) }
        trackLog("target window \(AXTextSource.attr(win, kAXTitleAttribute) as? String ?? "?") \(AXTextSource.frame(of: win).map { "\($0)" } ?? "?"), page \(AXTextSource.frame(of: web).map { "\($0)" } ?? "?")")
        tr.start(pid: t.pid, windowID: t.windowID, window: win, web: web, bar: fs.bar, position: AXFirefox.usesAnchor(pid: t.pid) ? { AXFirefox.anchorY() } : nil, viewportEl: fs.clipEl)   // Gecko: the web area has no frame; its first text element carries the page position
        fs.timer?.invalidate()
        let timer = Timer(timeInterval: 1 / FollowState.hz, repeats: true) { [weak self] _ in self?.driveTick() }
        RunLoop.main.add(timer, forMode: .common)
        fs.timer = timer
        if ProcessInfo.processInfo.environment["RA_TRACK_PROBE"] != nil {
            let probe = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
                guard self?.followMode == true else { return }
                guard let self else { return }
                let now = CACurrentMediaTime()
                trackLog("state: user idle \(String(format: "%.1f", now - self.fs.userAt)) s, away \(self.fs.awayAt.map { String(format: "%.1f s", now - $0) } ?? "no"), returning \(self.fs.returning), vel \(String(format: "%.2f", self.fs.vel)), err \(Int(self.fs.lastErr)) pt")
                Highlight.shared.probeAlignment { trackLog("probe: \($0)") }
            }
            RunLoop.main.add(probe, forMode: .common)
            fs.probe?.invalidate(); fs.probe = probe
        }
    }

    /// Housekeeping once per Reader tick (0.3 s): the tracker must be running while a page is followed.
    func followStep(_ t: ReadTarget) {
        if followMode, !ScrollTracker.shared.active, !moving { startFollowTracking(t) }
    }

    /// The page and / or the window moved (main thread, same pass as the sample): the overlay shifts by the measured delta, then the
    /// movement is classified as ours or the user's. The user's scrolling never restarts reading.
    private func trackChanged(_ s: ScrollTracker.Sample, _ prev: ScrollTracker.Sample) {
        Highlight.shared.track(s)
        if let f = TrackDump.handle { f.write("\(String(format: "%.3f", s.at)) \(String(format: "%.2f", s.rel)) \(String(format: "%.1f", s.origin.x)) \(String(format: "%.1f", s.origin.y)) \(String(format: "%.2f", fs.lastErr))\n".data(using: .utf8)!) }
        if abs(s.origin.x - prev.origin.x) >= 0.5 || abs(s.origin.y - prev.origin.y) >= 0.5 || s.size != prev.size { fs.logSettle = true }
        guard followMode, abs(s.rel - prev.rel) > 0.05 else { return }
        let now = CACurrentMediaTime()
        fs.lock.lock()
        let own = fs.ownRel, start = fs.burstStartRel, burst = fs.burst, lastSet = fs.lastSetAt
        fs.lock.unlock()
        let tol = 12 + 4 * abs(fs.vel)
        if burst, now - lastSet < 0.8, s.rel >= min(start, own) - tol, s.rel <= max(start, own) + tol { return }   // what we scrolled
        if now - fs.userAt > 0.6 { trackLog("scroll the user did (not ours): \(String(format: "%+.1f", s.rel - prev.rel)) pt so far; reading continues, the highlight follows the text") }
        fs.userAt = now
        fs.logSettle = true
        fs.lock.lock(); fs.burst = false; fs.anchorStale = true; fs.lock.unlock()
        fs.acc = 0; fs.vel = 0
    }

    /// ~100 ms after the last change: exact word boxes from Accessibility, and the visible rectangle.
    private func trackSettled(_ s: ScrollTracker.Sample) {
        fs.viewport = s.viewport
        let before = Highlight.shared.currentWordGeometry()?.rect
        let t0 = CACurrentMediaTime(), log = fs.logSettle
        fs.logSettle = false
        Highlight.shared.rebuild {
            guard log else { return }
            let after = Highlight.shared.currentWordGeometry()?.rect
            let err = (before != nil && after != nil) ? String(format: "shifted overlay was %+.1f / %+.1f pt (x / y) off the exact box", before!.midX - after!.midX, before!.midY - after!.midY) : "no word to compare"
            trackLog("settled: exact word boxes re-read from AX in \(Int((CACurrentMediaTime() - t0) * 1000)) ms; \(err)")
        }
    }

    // MARK: Controller (60 Hz, main thread)

    private func driveTick() {
        guard followMode, !moving, let t = target, let speaker, let s = ScrollTracker.shared.latest else { return }
        let now = CACurrentMediaTime()
        fs.lock.lock()
        if fs.burst, now - fs.lastSetAt > 0.8 { fs.burst = false; fs.anchorStale = true }
        let burst = fs.burst, want = fs.wantRel
        fs.lock.unlock()
        guard speaker.isSpeaking, !speaker.isPaused else { fs.vel = 0; fs.acc = 0; fs.noWordSince = nil; return }
        guard let g = Highlight.shared.currentWordGeometry() else {
            // Between sentences (the next one's word boxes are being read): keep creeping at the speed we had, for a moment.
            let since = fs.noWordSince ?? now
            fs.noWordSince = since
            if now - since < 1.5, abs(fs.vel) > 0.01, !userActiveNow(now), autoTurnPages, !holding, let s = ScrollTracker.shared.latest { command(fs.vel, s, t) }
            return
        }
        fs.noWordSince = nil
        let vp = s.viewport, r = g.rect
        guard vp.height > 100 else { return }
        let visible = r.maxY > vp.minY && r.minY < vp.maxY
        let userActive = now - fs.userAt < FollowState.returnAfter
        if !userActive { fs.awayAt = nil }
        else if visible { fs.awayAt = nil }
        else if fs.awayAt == nil { fs.awayAt = now; trackLog("the line left the visible area because of the user's scroll; reading continues") }
        if !visible, !userActive, !fs.returning {
            fs.returning = true
            trackLog("no user scrolling for \(FollowState.returnAfter) s: scrolling back to the line being read")
        }
        if userActive {
            if let a = fs.awayAt, now - a >= FollowState.jumpAfter {
                fs.awayAt = nil; fs.returning = false
                trackLog("the user kept the view away for \(Int(FollowState.jumpAfter)) s: reading jumps to the visible text")
                userMoved(t)
            }
            return
        }
        // Where the line is (or will be once what was already commanded has arrived); progress along the line adds a steady creep.
        let pred = burst ? want - s.rel : 0
        let u = r.midY + pred
        // (progress along the line is not used: a sentence starting mid-line would make it jump)
        let err = u - (vp.minY + FollowState.targetFraction * vp.height)
        let dead = max(1, 0.1 * r.height)
        var eff: CGFloat = 0
        if fs.returning {
            if abs(err) < max(0.6 * r.height, 0.02 * vp.height) { fs.returning = false; trackLog("back at the line") } else { eff = err }
        } else if err > dead { eff = err }
        fs.lastErr = err
        // Gentle (heavily smoothed: a steady creep that rides over pauses between sentences) while the line is near its place, firmer for
        // big distances (return trips, paragraph skips).
        let lines = abs(eff) / max(1, r.height)
        let far = min(1, max(0, (lines - 3) / 5))
        let gain = FollowState.gain * (0.08 + 0.92 * far)
        var step = eff == 0 ? 0 : (abs(eff) - dead) * gain * (eff < 0 ? -1 : 1)
        step = min(FollowState.maxStep, max(-FollowState.maxStep, step))
        let accel = FollowState.accel * (0.06 + 0.94 * far)
        step = min(fs.vel + accel, max(fs.vel - accel, step))   // eased start / stop
        if abs(step) < 0.01 { step = 0 }
        fs.vel = step
        guard autoTurnPages, !holding else { fs.acc = 0; return }
        command(step, s, t)
    }

    private func userActiveNow(_ now: CFTimeInterval) -> Bool { now - fs.userAt < FollowState.returnAfter }

    /// Scrolls the page down by `step` points (accumulated until it is worth one command to the scroll bar).
    private func command(_ step: CGFloat, _ s: ScrollTracker.Sample, _ t: ReadTarget) {
        fs.acc += step
        guard abs(fs.acc) >= 0.4 else { return }
        fs.lock.lock()
        if !fs.burst { fs.wantRel = s.rel; fs.ownRel = s.rel; fs.burstStartRel = s.rel; fs.burst = true; fs.anchorStale = true; fs.commands = 0 }
        fs.wantRel -= fs.acc
        let go = !fs.pumping; fs.pumping = true
        fs.lock.unlock()
        fs.acc = 0
        if go { fs.queue.async { self.pumpScroll(pid: t.pid, windowID: t.windowID) } }
    }

    /// Applies the newest wanted page position (tracker queue ordering: one command in flight, newest wins). The page's own vertical scroll bar is
    /// driven through Accessibility (Safari and Preview ignore posted scroll-wheel events for background processes); small pixel wheel events
    /// are posted to the process only when the scroll bar cannot be set.
    private func pumpScroll(pid: pid_t, windowID: CGWindowID) {
        fs.lock.lock()
        fs.pumping = false
        let want = fs.wantRel, stale = fs.anchorStale
        fs.lock.unlock()
        guard let web = fs.web, let s = ScrollTracker.shared.latest else { return }
        if fs.axWorks, let bar = fs.bar {
            if stale {   // re-pair the scroll-bar value with the page position while the page holds still
                let h = AXTextSource.frame(of: web)?.height ?? 0
                guard let v = AXTextSource.attr(bar, kAXValueAttribute) as? Double, h - s.viewport.height > 1 else { fs.axWorks = false; return }
                fs.lock.lock(); fs.anchorV = v; fs.anchorRel = s.rel; fs.range = h - s.viewport.height; fs.anchorStale = false; fs.lock.unlock()
            }
            fs.lock.lock(); let v0 = fs.anchorV, rel0 = fs.anchorRel, range = fs.range; fs.lock.unlock()
            // Someone else moved the page since our last command (the user, between two of our frames): do not overwrite it.
            if !stale, let now = AXTextSource.attr(bar, kAXValueAttribute) as? Double {
                fs.lock.lock(); let last = fs.lastSetV; fs.lock.unlock()
                if let last, abs(now - last) * Double(range) > 14 {
                    fs.lock.lock(); fs.burst = false; fs.anchorStale = true; fs.lock.unlock()
                    DispatchQueue.main.async { self.fs.userAt = CACurrentMediaTime(); self.fs.acc = 0; self.fs.vel = 0 }
                    return
                }
            }
            let v = min(1, max(0, v0 + Double((rel0 - want) / range)))
            let reached = rel0 - CGFloat(v - v0) * range
            let ok = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: v)) == .success
            if !ok { fs.axWorks = false; trackLog("scroll bar value cannot be set: falling back to scroll-wheel events"); return }
            fs.lock.lock()
            fs.lastSetV = v; fs.ownRel = reached; fs.lastSetAt = CACurrentMediaTime(); fs.commands += 1
            if reached > want + 0.5 { fs.wantRel = reached }   // at the end of the page: do not keep asking
            let n = fs.commands
            fs.lock.unlock()
            if n == 1 { trackLog("follow: scrolling via the AX scroll bar (value \(String(format: "%.4f", v0)) → \(String(format: "%.4f", v)), range \(Int(range)) pt)") }
        } else if AXFirefox.isFirefox(pid: pid) {   // no scroll bar, wheel events ignored in the background: arrow keys (48 pt each, animated by Firefox)
            fs.lock.lock(); let prev = fs.ownRel; fs.lock.unlock()
            let n = AXFirefox.keys(for: prev - want)
            if n != 0 { AXFirefox.post(keys: n, pid: pid) }
            fs.lock.lock()
            if n != 0 { fs.ownRel = prev - CGFloat(n) * AXFirefox.pointsPerKey; fs.commands += 1; if fs.commands <= 3 { trackLog("follow: Firefox arrow keys \(n) (\(Int(prev - want)) pt wanted)") } }
            fs.lastSetAt = CACurrentMediaTime()   // keeps the burst (and the fraction not yet worth a key press) alive
            fs.lock.unlock()
        } else if AXAccess.isChat(pid: pid) {   // Chromium / Electron transcript: no scroll bar; arrow keys posted to the process (40 pt each), AXScrollToVisible if they do nothing
            fs.lock.lock(); let prev = fs.ownRel; fs.lock.unlock()
            let n = Int(((prev - want) / AXChat.pointsPerKey).rounded(.towardZero))
            if n != 0 {
                if fs.chatKeys == 0 { fs.chatRel0 = s.rel }
                if !fs.chatKeysFailed, fs.chatKeys >= 12, abs(s.rel - fs.chatRel0) < 0.25 * Double(fs.chatKeys) * AXChat.pointsPerKey {
                    fs.chatKeysFailed = true
                    trackLog("follow: arrow keys do not scroll this transcript (\(Int(s.rel - fs.chatRel0)) pt after \(fs.chatKeys) presses; focus in the composer?): using AXScrollToVisible")
                }
                if fs.chatKeysFailed {
                    let now = CACurrentMediaTime()
                    if now - fs.chatNudgeAt > 0.35, let el = AXFirefox.offscreenCandidate(below: n > 0) {
                        fs.chatNudgeAt = now
                        let r = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
                        fs.lock.lock(); fs.ownRel = s.rel - (n > 0 ? 1 : -1) * 0; fs.commands += 1; fs.lock.unlock()
                        if fs.commands <= 3 { trackLog("follow: AXScrollToVisible (\(r.rawValue))") }
                    }
                } else {
                    AXFirefox.post(keys: n, pid: pid)
                    fs.chatKeys += abs(n)
                    fs.lock.lock(); fs.ownRel = prev - CGFloat(n) * AXChat.pointsPerKey; fs.commands += 1; fs.lock.unlock()
                    if fs.commands <= 3 { trackLog("follow: chat arrow keys \(n) (\(Int(prev - want)) pt wanted)") }
                }
            }
            fs.lock.lock(); fs.lastSetAt = CACurrentMediaTime(); fs.lock.unlock()
        } else {
            fs.lock.lock(); let prev = fs.ownRel; fs.lock.unlock()
            let d = Int32(((prev - want)).rounded())
            if d != 0 {
                fs.lock.lock(); fs.commands += 1; let n = fs.commands; fs.lock.unlock()
                if n <= 3 { trackLog("follow: scroll-wheel event \(d * FollowState.wheelSign) px at \(Int(s.viewport.midX)),\(Int(s.viewport.midY)) to pid \(pid)") }
                Reader.postScroll(d * FollowState.wheelSign, at: CGPoint(x: s.viewport.midX, y: s.viewport.midY), pid: pid, windowID: windowID)
                fs.lock.lock(); fs.ownRel = prev - CGFloat(d); fs.lastSetAt = CACurrentMediaTime(); fs.lock.unlock()
            }
        }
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

/// Test hook (env RA_TRACK_DUMP=<file>): every tracked change as "time rel originX originY err" for offline smoothness analysis.
enum TrackDump {
    static let handle: FileHandle? = {
        guard let p = ProcessInfo.processInfo.environment["RA_TRACK_DUMP"] else { return nil }
        FileManager.default.createFile(atPath: p, contents: nil)
        return FileHandle(forWritingAtPath: p)
    }()
}
