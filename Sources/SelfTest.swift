import AppKit

/// Hidden hands-free check: `--selftest-pages <dir> [--selftest-voice <id>] [--selftest-speed <x>]` (env READALOUD_FAKE_SOURCE=ocr|ax).
/// Reads <dir>/1.txt, 2.txt, ... (blank-line separated paragraphs, one file per page) through the real Reader/Speaker pipeline without any
/// window, then compares the spoken sentence sequence to the expected one (pages concatenated, scrolled overlap removed) and logs PASS/FAIL.
final class SelfTest {
    static let shared = SelfTest()
    private(set) var active = false
    private var spoken: [String] = [], expected: [String] = []
    private var queueDone = false, docDone = false
    private var origVoice = "", origSpeed = 1.0, started = Date(), done = false

    static func configure(args: [String], speaker: Speaker) {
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
    static func expectedSentences(_ dir: String) -> [String] {
        var out: [String] = [], n = 1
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
    func record(_ sentence: String) { if active { spoken.append(sentence); queueDone = false } }
    /// Done once the queue has run dry AFTER the reader declared the document finished (the two events arrive in either order).
    func queueEnded(documentEnded: Bool) { if active { queueDone = true; if documentEnded { finish(why: "end") } } }
    func documentEnded() { if active { docDone = true; if queueDone { finish(why: "end") } } }

    private func finish(why: String) {
        guard active, !done else { return }
        done = true
        let e = expected.map(Reader.norm), s = spoken.map(Reader.norm)
        var problems: [String] = []
        // Greedy in-order walk: anything expected but not matched next is "missing", anything spoken that does not match is "extra/repeated".
        var i = 0, j = 0
        while i < e.count || j < s.count {
            if i < e.count, j < s.count, e[i] == s[j] { i += 1; j += 1; continue }
            if j < s.count, i > 0, s[j] == e[i - 1] || (i < e.count && !e[i...].contains(s[j])) { problems.append("repeated/extra: \"\(spoken[j].prefix(50))\""); j += 1; continue }
            if i < e.count { problems.append("missing: \"\(expected[i].prefix(50))\""); i += 1; continue }
            j += 1
        }
        if why == "timeout" { problems.append("timed out before the end of the document") }
        let ok = problems.isEmpty
        appLog("selftest: \(ok ? "PASS" : "FAIL") (\(why)) voiceRestarts=\(voiceRestarts) spoken=\(spoken.count) expected=\(expected.count) in \(Int(Date().timeIntervalSince(started))) s" + (ok ? "" : "\n  " + problems.joined(separator: "\n  ")))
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
