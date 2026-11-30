import AppKit

/// Hidden hands-free check: `--selftest-pages <dir> [--selftest-voice <id>] [--selftest-speed <x>]` (env READALOUD_FAKE_SOURCE=ocr|ax).
/// Reads <dir>/1.txt, 2.txt, ... (blank-line separated paragraphs, one file per page) through the real Reader/Speaker pipeline without any
/// window, then compares the spoken sentence sequence to the expected one (pages concatenated, scrolled overlap removed) and logs PASS/FAIL.
final class SelfTest {
    static let shared = SelfTest()
    private(set) var active = false
    private var spoken: [String] = [], expected: [String] = []
    private var segments: [(page: Int, at: Int)] = [(1, 0)]   // manual moves: page the fake window jumped to and spoken.count at that moment
    private var queueDone = false, docDone = false
    private var origVoice = "", origSpeed = 1.0, started = Date(), done = false

    static func configure(args: [String], speaker: Speaker) {
        #if KOKORO
        if args.contains("--selftest-pauses") { SelfTestPauses.run(); return }
        #endif
        if args.contains("--selftest-text") { DispatchQueue.main.async { SelfTestText.run() }; return }
        if let i = args.firstIndex(of: "--selftest-coverage"), i + 1 < args.count { DispatchQueue.main.async { SelfTestAlign.run(path: args[i + 1]) }; return }
        guard let i = args.firstIndex(of: "--selftest-pages"), i + 1 < args.count else { return }
        let dir = args[i + 1]
        func opt(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let t = shared
        t.active = true; t.origVoice = speaker.voiceID; t.origSpeed = speaker.speed
        setenv("READALOUD_FAKE_PAGES", dir, 1)
        t.expected = expectedSentences(dir)
        let src = ProcessInfo.processInfo.environment["READALOUD_FAKE_SOURCE"] ?? "ax"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if let v = opt("--selftest-voice") { speaker.voiceID = v }
            if let s = opt("--selftest-speed").flatMap(Double.init) { speaker.speed = s }
            appLog("selftest: start dir=\(dir) source=\(src) voice=\(speaker.voiceID) speed=\(speaker.speed) expected=\(t.expected.count) sentences")
            t.started = Date()
            Reader.shared.startSelfTest()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (Double(opt("--selftest-timeout") ?? "") ?? 150)) { t.finish(why: "timeout") }
    }

    /// Pages 1.txt, 2.txt, ... split into sentences; the leading sentences of a page that repeat the end of the text so far are dropped.
    static func expectedSentences(_ dir: String, from first: Int = 1) -> [String] {
        var out: [String] = [], n = first
        while let txt = try? String(contentsOfFile: "\(dir)/\(n).txt") {
            let page = txt.components(separatedBy: "\n\n").filter { !$0.isEmpty }.flatMap { Speaker.split($0) }
            let q = out.suffix(60).map(Reader.norm), p = page.map(Reader.norm)
            var drop = 0
            for k in stride(from: min(q.count, p.count), through: 1, by: -1) where Array(q.suffix(k)) == Array(p.prefix(k)) { drop = k; break }
            out += page.dropFirst(drop); n += 1
        }
        return out
    }

    private var voiceRestarts = 0
    func voiceRestart() { if active { voiceRestarts += 1; queueDone = false } }
    func record(_ sentence: String) {
        guard active else { return }
        spoken.append(sentence); queueDone = false
        if spoken.count == 1 { scheduleManualMoves() }
    }
    func userMoved() { if active { segments.append((Reader.fakeIndex, spoken.count)); queueDone = false } }

    /// READALOUD_FAKE_MANUAL="3@2.5,2@14": N seconds after the first sentence is spoken, the fake window switches to that page without our key.
    /// READALOUD_FAKE_BLANK=<n>: the first n captures after each such move are blank (retry test).
    private func scheduleManualMoves() {
        let env = ProcessInfo.processInfo.environment
        // READALOUD_FAKE_UNCAPTURABLE="4@6,20@5": at second 4 the fake window cannot be captured for 6 s, again at 20 s for 5 s.
        for step in (env["READALOUD_FAKE_UNCAPTURABLE"] ?? "").split(separator: ",") {
            let a = step.split(separator: "@")
            guard a.count == 2, let at = Double(a[0]), let dur = Double(a[1]) else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { Reader.fakeDown = true; appLog("selftest: fake window uncapturable for \(dur) s") }
            DispatchQueue.main.asyncAfter(deadline: .now() + at + dur) { Reader.fakeDown = false; appLog("selftest: fake window capturable again") }
        }
        guard let spec = env["READALOUD_FAKE_MANUAL"] else { return }
        for step in spec.split(separator: ",") {
            let a = step.split(separator: "@")
            guard a.count == 2, let page = Int(a[0]), let at = Double(a[1]) else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                Reader.fakeIndex = page; Reader.fakeBlankLeft = Int(env["READALOUD_FAKE_BLANK"] ?? "") ?? 0
                appLog("selftest: fake manual page change -> page \(page)")
            }
        }
    }
    /// Done once the queue has run dry AFTER the reader declared the document finished (the two events arrive in either order).
    func queueEnded(documentEnded: Bool) { if active { queueDone = true; if documentEnded { finish(why: "end") } } }
    func documentEnded() { if active { docDone = true; if queueDone { finish(why: "end") } } }

    private var dir: String { ProcessInfo.processInfo.environment["READALOUD_FAKE_PAGES"] ?? "" }

    /// Greedy in-order walk: anything expected but not matched next is "missing", anything spoken that does not match is "extra/repeated".
    private static func compare(_ expected: [String], _ spoken: [String]) -> [String] {
        let e = expected.map(Reader.norm), s = spoken.map(Reader.norm)
        var problems: [String] = []
        var i = 0, j = 0
        while i < e.count || j < s.count {
            if i < e.count, j < s.count, e[i] == s[j] { i += 1; j += 1; continue }
            if j < s.count, i > 0, s[j] == e[i - 1] || (i < e.count && !e[i...].contains(s[j])) { problems.append("repeated/extra: \"\(spoken[j].prefix(50))\""); j += 1; continue }
            if i < e.count { problems.append("missing: \"\(expected[i].prefix(50))\""); i += 1; continue }
            j += 1
        }
        return problems
    }

    private func finish(why: String) {
        guard active, !done else { return }
        done = true
        var problems: [String] = []
        // Each manual move starts a new segment that must begin at its page's first sentence; earlier segments only need to be a correct prefix.
        for (k, seg) in segments.enumerated() {
            let end = k + 1 < segments.count ? segments[k + 1].at : spoken.count
            let sp = Array(spoken[seg.at..<max(seg.at, end)])
            var ex = k == 0 && segments.count == 1 ? expected : Self.expectedSentences(dir, from: seg.page)
            if k + 1 < segments.count { ex = Array(ex.prefix(sp.count)) }
            problems += Self.compare(ex, sp)
        }
        if why == "timeout" { problems.append("timed out before the end of the document") }
        let ok = problems.isEmpty
        appLog("selftest: \(ok ? "PASS" : "FAIL") (\(why)) moves=\(segments.count - 1) voiceRestarts=\(voiceRestarts) spoken=\(spoken.count) expected=\(expected.count) in \(Int(Date().timeIntervalSince(started))) s" + (ok ? "" : "\n  " + problems.joined(separator: "\n  ")))
        if let v = Optional(origVoice), !v.isEmpty { Reader.shared.speaker?.voiceID = v }
        Reader.shared.speaker?.speed = origSpeed
        Reader.shared.speaker?.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(ok ? 0 : 1) }
    }
}

extension Reader {
    func startSelfTest() {
        start(ReadTarget(pid: getpid(), appName: "SelfTest", bundleID: "com.apple.Preview", title: "selftest", windowID: 0, frame: .zero), useSaved: false)
    }
}
