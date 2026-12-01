import Foundation
import CoreGraphics

// "Magic cleanup": optional, explicit-click-only. The page's extracted blocks go to the Codex CLI (model gpt-6-luna, low reasoning effort), which only
// SELECTS which blocks are the main readable text (ids, in reading order). Text is never rewritten, so highlighting and offsets keep working.
// Any failure (no CLI, timeout, bad JSON, invalid ids) falls back to the rule-based text.

struct MagicBlock { let id: Int; let text: String; let hint: String }
struct MagicResult: Equatable { let keep: [Int]; let title: String; let notes: String }

enum MagicError: Error, CustomStringConvertible {
    case noCLI, launch(String), timeout, cancelled, exit(Int32, String), badJSON(String), invalid(String), tooLarge
    var description: String {
        switch self {
        case .noCLI: return "codex CLI not found"
        case .launch(let s): return "could not launch: \(s)"
        case .timeout: return "timed out"
        case .cancelled: return "cancelled"
        case .exit(let c, let s): return "exit \(c): \(s)"
        case .badJSON(let s): return "not valid JSON (\(s))"
        case .invalid(let s): return "invalid result (\(s))"
        case .tooLarge: return "page too large"
        }
    }
}

enum MagicClean {
    static let model = "gpt-6-luna"
    static var timeout: TimeInterval { Double(ProcessInfo.processInfo.environment["READALOUD_MAGIC_TIMEOUT"] ?? "") ?? 25 }
    static let maxBlockChars = 500, maxPromptChars = 70_000

    // MARK: Blocks and prompt

    /// Numbered blocks from a chunk's paragraphs, with light hints (word count, heading guess, position on the window).
    static func blocks(from c: Chunk, window: CGRect) -> [MagicBlock] {
        let win = c.win == .zero ? window : c.win
        return c.paras.enumerated().map { (i, p) in
            let words = p.split(whereSeparator: \.isWhitespace).count
            var h = ["\(words)w"]
            if words <= 12, let last = p.trimmingCharacters(in: .whitespaces).last, !".!?…\"”’)".contains(last) { h.append("heading-like") }
            if i < c.frames.count, let f = c.frames[i], win.width > 1, win.height > 1 {
                func pct(_ v: CGFloat) -> Int { max(0, min(100, Int((v * 100).rounded()))) }
                h.append("y=\(pct((f.minY - win.minY) / win.height))%")
                h.append("x=\(pct((f.minX - win.minX) / win.width))-\(pct((f.maxX - win.minX) / win.width))%")
            }
            return MagicBlock(id: i, text: p, hint: h.joined(separator: " "))
        }
    }

    static func prompt(blocks: [MagicBlock], pageTitle: String?) -> String {
        var s = """
        You are a reading assistant that selects the main readable text of a web page or document so it can be read aloud.
        Below are numbered text blocks extracted from the page, in on-screen order, each with a few hints (word count, heading-like, vertical/horizontal position as a percentage of the window).

        Select ONLY the blocks that are the main readable content: the title, authors, abstract, section headings and body prose.
        EXCLUDE: ads and sponsored text, navigation, menus, sidebars, "related"/"recommended" lists, comments, cookie/newsletter/subscribe/sign-in text, footers, share buttons,
        captions of figures and tables and the tables themselves (unless the block is real prose), reference lists and bibliographies, page headers/footers/page numbers, and math/formula garbage or stray symbols.
        Do NOT rewrite, merge, shorten or invent text. You only choose block ids.

        Reply with STRICT JSON only (no markdown fences, no commentary), exactly this shape:
        {"keep":[<block ids in the order they should be read>],"title":"<the page's title>","notes":"<one short sentence on what you dropped>"}
        Use each id at most once. Use only ids that appear below.

        """
        if let t = pageTitle, !t.isEmpty { s += "\nWindow title: \(t)\n" }
        s += "\nBLOCKS:\n"
        for b in blocks {
            let t = b.text.replacingOccurrences(of: "\n", with: " ")
            s += "[\(b.id)] (\(b.hint)) \(t.count > maxBlockChars ? String(t.prefix(maxBlockChars)) + "…" : t)\n"
        }
        return s
    }

    // MARK: Parsing and validation

    static func parse(_ raw: String, count: Int) throws -> MagicResult {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b else { throw MagicError.badJSON("no object") }
        let json = String(raw[a...b])
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { throw MagicError.badJSON("parse error") }
        guard let arr = obj["keep"] as? [Any] else { throw MagicError.invalid("missing keep") }
        var ids: [Int] = [], seen = Set<Int>()
        for v in arr {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == Double(n.intValue) else { throw MagicError.invalid("non-integer id") }
            let i = n.intValue
            guard i >= 0, i < count else { throw MagicError.invalid("id \(i) out of range") }
            guard seen.insert(i).inserted else { throw MagicError.invalid("duplicate id \(i)") }
            ids.append(i)
        }
        guard !ids.isEmpty else { throw MagicError.invalid("empty keep") }
        return MagicResult(keep: ids, title: (obj["title"] as? String) ?? "", notes: (obj["notes"] as? String) ?? "")
    }

    // MARK: Running the CLI

    /// READALOUD_MAGIC_CMD (a script; test hook) or the installed Codex CLI.
    static func executable() -> String? {
        let fm = FileManager.default
        if let c = ProcessInfo.processInfo.environment["READALOUD_MAGIC_CMD"], !c.isEmpty { return fm.isExecutableFile(atPath: c) ? c : nil }
        let home = NSHomeDirectory()
        for p in ["\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"] where fm.isExecutableFile(atPath: p) { return p }
        return nil
    }

    static func arguments(workDir: String, outFile: String) -> [String] {
        ["exec", "-m", model, "-c", "model_reasoning_effort=\"low\"", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral",
         "-C", workDir, "-o", outFile, "-"]
    }

    /// One CLI invocation; `cancel()` terminates the process. The completion runs on the main queue exactly once (unless cancelled before it fires).
    final class Run {
        private var process: Process?
        private let lock = NSLock()
        private var finished = false, cancelledFlag = false, timedOut = false
        func cancel() {
            lock.lock(); cancelledFlag = true; let p = process; lock.unlock()
            Run.kill(p)
        }
        fileprivate static func kill(_ p: Process?) {
            guard let p, p.isRunning else { return }
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { if p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) } }
        }

        func start(prompt: String, completion: @escaping (Result<String, MagicError>) -> Void) {
            guard let exe = MagicClean.executable() else { DispatchQueue.main.async { completion(.failure(.noCLI)) }; return }
            let dir = NSTemporaryDirectory() + "readaloud-magic-\(UUID().uuidString)"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let out = dir + "/last.txt"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = MagicClean.arguments(workDir: dir, outFile: out)
            p.currentDirectoryURL = URL(fileURLWithPath: dir)
            let inp = Pipe(), so = Pipe(), se = Pipe()
            p.standardInput = inp; p.standardOutput = so; p.standardError = se
            lock.lock(); process = p; let already = cancelledFlag; lock.unlock()
            if already { try? FileManager.default.removeItem(atPath: dir); return }
            do { try p.run() } catch {
                try? FileManager.default.removeItem(atPath: dir)
                DispatchQueue.main.async { completion(.failure(.launch(error.localizedDescription))) }; return
            }
            let tmo = MagicClean.timeout
            DispatchQueue.global().asyncAfter(deadline: .now() + tmo) { [weak self] in
                guard let self, p.isRunning else { return }
                self.lock.lock(); self.timedOut = true; self.lock.unlock()
                Run.kill(p)
            }
            DispatchQueue.global().async { inp.fileHandleForWriting.write(Data(prompt.utf8)); try? inp.fileHandleForWriting.close() }
            var outData = Data(), errData = Data()
            let group = DispatchGroup()
            group.enter(); DispatchQueue.global().async { outData = so.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            group.enter(); DispatchQueue.global().async { errData = se.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            DispatchQueue.global().async { [self] in
                p.waitUntilExit(); group.wait()
                lock.lock(); let c = cancelledFlag, t = timedOut; finished = true; lock.unlock()
                var res: Result<String, MagicError>
                if c { res = .failure(.cancelled) }
                else if t { res = .failure(.timeout) }
                else if p.terminationStatus != 0 {
                    let tail = String(decoding: errData.suffix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    res = .failure(.exit(p.terminationStatus, tail))
                } else {
                    let file = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
                    res = .success(file.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(decoding: outData, as: UTF8.self) : file)
                }
                try? FileManager.default.removeItem(atPath: dir)
                if !c { DispatchQueue.main.async { completion(res) } }
            }
        }
    }

    // MARK: Mapping the result back onto a chunk

    /// Keeps only `keep` blocks (ids index `origNorms`, the normalised block texts the AI saw) of chunk `c`, in the AI's order when that can be
    /// done safely. Words are only re-ordered when the order changes (and then only if every kept paragraph aligns); otherwise they stay as they are.
    static func apply(_ c: Chunk, origNorms: [String], keep: [Int]) -> Chunk? {
        var pool: [String: [Int]] = [:]   // norm -> paragraph indices in c, in order
        for (i, p) in c.paras.enumerated() { pool[Reader.norm(p), default: []].append(i) }
        var picked: [Int] = [], unknown = false
        var used = Set<Int>()
        for id in keep where id < origNorms.count {
            if let i = pool[origNorms[id]]?.first(where: { !used.contains($0) }) { picked.append(i); used.insert(i) } else { unknown = true }
        }
        let known = Set(origNorms)
        if c.paras.contains(where: { !known.contains(Reader.norm($0)) }) { unknown = true }   // the page changed since the AI looked at it
        guard !picked.isEmpty, !unknown else { return nil }
        let inOrder = picked.sorted()
        let aiOrder = picked == inOrder ? inOrder : picked
        var out = c
        if aiOrder != inOrder, !c.words.isEmpty {
            // Re-order the word list to match: align every original paragraph to its word range first.
            var ranges: [Int: Range<Int>] = [:], cursor = 0
            for i in inOrder {
                let al = WordMapper.align(WordMapper.tokenize(c.paras[i]), c.words, from: cursor).flatMap { $0 }
                guard let lo = al.min(), let hi = al.max(), lo >= cursor else { return applyKeepingOrder(c, inOrder) }
                ranges[i] = lo..<(hi + 1); cursor = hi + 1
            }
            out.words = aiOrder.flatMap { Array(c.words[ranges[$0]!]) }
        }
        out.paras = aiOrder.map { c.paras[$0] }
        out.frames = aiOrder.map { $0 < c.frames.count ? c.frames[$0] : nil }
        return out
    }

    private static func applyKeepingOrder(_ c: Chunk, _ idx: [Int]) -> Chunk {
        var out = c
        out.paras = idx.map { c.paras[$0] }
        out.frames = idx.map { $0 < c.frames.count ? c.frames[$0] : nil }
        return out
    }
}
