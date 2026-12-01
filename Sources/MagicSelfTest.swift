import Foundation

/// `--selftest-magic`: prompt / JSON validation / fallback / runner (fake CLI scripts via READALOUD_MAGIC_CMD) / chunk mapping. Logs PASS/FAIL and exits.
enum MagicSelfTest {
    /// `--selftest-magic-real <pagesDir>`: ONE real call of the real CLI on <pagesDir>/1.txt (fake-pages source); logs timing, kept ids and the resulting text.
    static func runReal(dir: String) {
        setenv("READALOUD_FAKE_PAGES", dir, 1); unsetenv("READALOUD_MAGIC_CMD")
        let tgt = ReadTarget(pid: 0, appName: "Fake", bundleID: nil, title: "Lighthouse Keepers", windowID: 0, frame: .zero)
        let m = MagicCleaner.shared
        m.reset(for: tgt); m.start(tgt)
        let t0 = Date()
        DispatchQueue.global().async {
            while true {
                var s = MagicCleaner.State.loading; DispatchQueue.main.sync { s = m.state }
                if s != .loading || Date().timeIntervalSince(t0) > 40 { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            var st = MagicCleaner.State.idle; DispatchQueue.main.sync { st = m.state; m.armForRead(windowID: 0) }
            let paras = ((try? String(contentsOfFile: dir + "/1.txt")) ?? "").components(separatedBy: "\n\n").filter { !$0.isEmpty }
            let c = Chunk(paras: paras, frames: paras.map { _ in nil }, source: "ax")
            let out = m.apply(c, target: tgt).paras
            appLog("magic-real: state=\(st) total \(Int(Date().timeIntervalSince(t0) * 1000)) ms; \(paras.count) blocks -> \(out.count) kept")
            for p in out { appLog("magic-real: KEPT \(p.prefix(70))") }
            exit(0)
        }
    }

    static func run() {
        DispatchQueue.global().async {
            var fails = 0
            func check(_ ok: Bool, _ name: String) { appLog("magic-selftest: \(ok ? "ok  " : "FAIL") \(name)"); if !ok { fails += 1 } }
            let dir = NSTemporaryDirectory() + "readaloud-magictest-\(UUID().uuidString)"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            func script(_ name: String, _ body: String) -> String {
                let p = "\(dir)/\(name)"; try? ("#!/bin/bash\n" + body + "\n").write(toFile: p, atomically: true, encoding: .utf8)
                chmod(p, 0o755); return p
            }
            func nw(_ s: String) -> Int { WordMapper.tokenize(s).filter { !$0.norm.isEmpty }.count }
            // Parsing / validation
            func parses(_ s: String, _ n: Int = 5) -> MagicResult? { try? MagicClean.parse(s, count: n) }
            check(parses(#"{"keep":[0,2,1],"title":"T","notes":"n"}"#)?.keep == [0, 2, 1], "parse basic")
            check(parses("```json\n{\"keep\":[1,2],\"title\":\"T\"}\n```")?.keep == [1, 2], "parse fenced")
            check(parses("Sure! {\"keep\":[3]} done")?.keep == [3], "parse with chatter")
            check(parses(#"{"keep":[1,1]}"#) == nil, "reject duplicate ids")
            check(parses(#"{"keep":[0,9]}"#) == nil, "reject out-of-range id")
            check(parses(#"{"keep":[-1]}"#) == nil, "reject negative id")
            check(parses(#"{"keep":[]}"#) == nil, "reject empty keep")
            check(parses(#"{"keep":["a"]}"#) == nil, "reject non-integer id")
            check(parses(#"{"keep":[1.5]}"#) == nil, "reject fractional id")
            check(parses(#"{"title":"x"}"#) == nil, "reject missing keep")
            check(parses("no json here") == nil, "reject no json")
            // Prompt
            let paras = ["Page Title", "Buy now! Sponsored ad.", "First body paragraph of the article. It has two sentences.", "Related: other stories", "Second body paragraph here. Fine."]
            let chunk = Chunk(paras: paras, frames: paras.map { _ in CGRect(x: 100, y: 50, width: 400, height: 20) }, source: "ax", words: [], win: CGRect(x: 0, y: 0, width: 800, height: 600))
            let blocks = MagicClean.blocks(from: chunk, window: .zero)
            let pr = MagicClean.prompt(blocks: blocks, pageTitle: "Test Page")
            check(blocks.count == 5 && pr.contains("[0] (") && pr.contains("[4] (") && pr.contains("STRICT JSON") && pr.contains("Test Page") && pr.contains("heading-like"), "prompt has numbered blocks, hints, strict-JSON instruction")
            check(MagicClean.arguments(workDir: "/w", outFile: "/o").joined(separator: " ").contains("-m gpt-6-luna -c model_reasoning_effort=\"low\""), "arguments: model + low effort")
            // Chunk mapping
            let norms = paras.map { Reader.norm($0) }
            let a = MagicClean.apply(chunk, origNorms: norms, keep: [0, 2, 4])
            check(a?.paras == [paras[0], paras[2], paras[4]] && a?.frames.count == 3, "apply: drops blocks, keeps order")
            let b = MagicClean.apply(chunk, origNorms: norms, keep: [2, 0])
            check(b?.paras == [paras[2], paras[0]], "apply: AI order")
            var ch2 = chunk
            ch2.words = paras.flatMap { WordMapper.tokenize($0).filter { !$0.norm.isEmpty }.map { SourceWord(norm: $0.norm) } }
            let c2 = MagicClean.apply(ch2, origNorms: norms, keep: [4, 2])
            check(c2?.words.first?.norm == "second" && c2?.words.count == nw(paras[2]) + nw(paras[4]), "apply: words re-ordered with paragraphs")
            var ch3 = chunk; ch3.paras[1] = "Totally different new text"
            check(MagicClean.apply(ch3, origNorms: norms, keep: [0, 2]) == nil, "apply: page changed -> nil (fallback)")
            // Runner with fake CLIs
            let good = script("good.sh", "cat > \"\(dir)/stdin.txt\"; echo \"$@\" > \"\(dir)/args.txt\"; echo '{\"keep\":[0,2,4],\"title\":\"Page Title\",\"notes\":\"dropped ad\"}'")
            func runCLI(_ cmd: String, timeout: String = "25") -> Result<String, MagicError> {
                setenv("READALOUD_MAGIC_CMD", cmd, 1); setenv("READALOUD_MAGIC_TIMEOUT", timeout, 1)
                let sem = DispatchSemaphore(value: 0); var out: Result<String, MagicError> = .failure(.cancelled)
                MagicClean.Run().start(prompt: pr) { out = $0; sem.signal() }
                _ = sem.wait(timeout: .now() + 20); return out
            }
            if case .success(let o) = runCLI(good) { check((try? MagicClean.parse(o, count: 5))?.keep == [0, 2, 4], "runner: canned JSON round trip") } else { check(false, "runner: canned JSON round trip") }
            let args = (try? String(contentsOfFile: "\(dir)/args.txt")) ?? "", stdin = (try? String(contentsOfFile: "\(dir)/stdin.txt")) ?? ""
            check(args.contains("exec -m gpt-6-luna") && args.contains("model_reasoning_effort=\"low\"") && args.contains("--sandbox read-only") && args.hasSuffix("-\n"), "runner: CLI args (\(args.trimmingCharacters(in: .whitespacesAndNewlines)))")
            check(stdin == pr, "runner: prompt delivered on stdin")
            let wf = script("outfile.sh", "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && o=\"$2\"; shift; done; cat >/dev/null; echo '{\"keep\":[1]}' > \"$o\"; echo ignored")
            if case .success(let o) = runCLI(wf) { check((try? MagicClean.parse(o, count: 5))?.keep == [1], "runner: prefers --output-last-message file") } else { check(false, "runner: -o file") }
            let bad = script("bad.sh", "cat >/dev/null; echo 'model gpt-6-luna not supported' >&2; exit 3")
            if case .failure(let e) = runCLI(bad), case .exit(3, _) = e { check(true, "runner: non-zero exit -> failure") } else { check(false, "runner: non-zero exit") }
            let junk = script("junk.sh", "cat >/dev/null; echo 'I could not do it'")
            if case .success(let o) = runCLI(junk) { check((try? MagicClean.parse(o, count: 5)) == nil, "runner: junk output fails validation") } else { check(false, "runner: junk") }
            let hang = script("hang.sh", "cat >/dev/null; sleep 30")
            let t0 = Date()
            if case .failure(.timeout) = runCLI(hang, timeout: "1") { check(Date().timeIntervalSince(t0) < 6, "runner: timeout kills the process (\(String(format: "%.1f", Date().timeIntervalSince(t0))) s)") } else { check(false, "runner: timeout") }
            if case .failure(.noCLI) = runCLI("\(dir)/missing") { check(true, "runner: missing CLI") } else { check(false, "runner: missing CLI") }
            // Cancel
            setenv("READALOUD_MAGIC_CMD", hang, 1); setenv("READALOUD_MAGIC_TIMEOUT", "25", 1)
            let r = MagicClean.Run(); var called = false
            r.start(prompt: pr) { _ in called = true }
            Thread.sleep(forTimeInterval: 0.5); r.cancel(); Thread.sleep(forTimeInterval: 1.0)
            check(!called, "cancel: completion not called")
            // End-to-end through MagicCleaner with the fake-pages source
            let pages = "\(dir)/pages"; try? FileManager.default.createDirectory(atPath: pages, withIntermediateDirectories: true)
            try? paras.joined(separator: "\n\n").write(toFile: pages + "/1.txt", atomically: true, encoding: .utf8)
            setenv("READALOUD_FAKE_PAGES", pages, 1)
            let tgt = ReadTarget(pid: 0, appName: "Fake", bundleID: nil, title: "Test Page", windowID: 0, frame: .zero)
            func e2e(_ cmd: String, cache: Bool = false) -> (state: MagicCleaner.State, notice: String?, out: [String]) {
                setenv("READALOUD_MAGIC_CMD", cmd, 1)
                let m = MagicCleaner.shared
                DispatchQueue.main.sync { if !cache { m.clearCache() }; m.reset(for: tgt); m.start(tgt) }
                let end = Date().addingTimeInterval(20)
                while Date() < end { var s = MagicCleaner.State.loading; DispatchQueue.main.sync { s = m.state }; if s != .loading { break }; Thread.sleep(forTimeInterval: 0.1) }
                Thread.sleep(forTimeInterval: 0.2)
                var st = MagicCleaner.State.idle, nt: String?
                DispatchQueue.main.sync { st = m.state; nt = m.notice; m.armForRead(windowID: 0) }
                return (st, nt, m.apply(chunk, target: tgt).paras)
            }
            let ok = e2e(good); check(ok.state == .done && ok.out == [paras[0], paras[2], paras[4]], "e2e: success reads only kept blocks")
            let ok2 = e2e(good, cache: true); check(ok2.state == .done && ok2.out.count == 3, "e2e: cached second run")
            let f1 = e2e(bad); check(f1.state == .idle && f1.notice == MagicCleaner.failText && f1.out == paras, "e2e: CLI failure -> notice + standard text")
            let f2 = e2e(junk); check(f2.state == .idle && f2.notice == MagicCleaner.failText && f2.out == paras, "e2e: junk -> notice + standard text")
            setenv("READALOUD_MAGIC_TIMEOUT", "1", 1)
            let f3 = e2e(hang); check(f3.state == .idle && f3.out == paras, "e2e: timeout -> standard text")
            try? FileManager.default.removeItem(atPath: dir)
            appLog("magic-selftest: \(fails == 0 ? "PASS" : "FAIL (\(fails))")")
            exit(fails == 0 ? 0 : 1)
        }
    }
}
