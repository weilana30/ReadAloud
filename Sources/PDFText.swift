import AppKit
import ApplicationServices
import PDFKit

/// Reading a PDF shown in Preview from the FILE instead of the screen: the document is opened with PDFKit, cleaned of page furniture
/// (running headers / footers, page and line numbers, margin stamps, footnotes, captions, tables, references), ordered by position
/// (columns), and its words are given screen boxes by mapping PDF page coordinates into each page's on-screen AX frame.
/// Anything that fails (no file, not a PDF, locked, AX pages don't match the file) returns nil and the screen paths take over.

// MARK: Model

struct PWord {
    var text: String
    var extra = ""             // punctuation that followed a removed citation marker, spoken after `text`
    var rect: CGRect           // PDF page space
    var size: CGFloat
    var drop = false
}

struct PLine {
    var words: [PWord]
    var rect: CGRect
    var size: CGFloat
    var bold = false
    var rotated = false
    var segs = 1               // number of pieces the visual line was split into (columns / table cells)
    var kept: [PWord] { words.filter { !$0.drop } }
    var text: String { kept.map { $0.text + $0.extra }.joined(separator: " ") }
}

struct PPara {
    var lines: [PLine]
    var heading = false
    var page = 0
}

/// Result of cleaning one page, in reading order.
struct PageText { var paras: [PPara]; var hitReferences = false }

final class PDFModel {
    let doc: PDFDocument
    let url: URL
    private let lock = NSLock()
    private var sizeBody: CGFloat = 10
    private var bandKeys = Set<String>()       // normalised running header / footer texts
    private var bodyLeft: CGFloat = 0, bodyRight: CGFloat = 10_000
    private var cache: [Int: PageText] = [:]
    private var statsDone = false
    private(set) var refPage: Int?             // first page holding a References heading (nil = none)
    var hasText = false

    init?(url: URL) {
        guard let d = PDFDocument(url: url), !d.isLocked, d.pageCount > 0 else { return nil }
        doc = d; self.url = url
    }

    var pageCount: Int { doc.pageCount }

    static let refRegex = try! NSRegularExpression(pattern: "^\\s*(?:\\d+\\.?|[IVX]+\\.?)?\\s*(references|bibliography|works cited|literature cited|reference list)\\s*:?\\s*$", options: .caseInsensitive)
    static func isRefHeading(_ s: String) -> Bool { refRegex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }

    // MARK: Raw lines

    static func rawLines(_ page: PDFPage) -> [PLine] {
        guard let s = page.string, !s.isEmpty else { return [] }
        let ns = s as NSString
        let att = page.attributedString
        let fonts = att != nil && att!.length == ns.length ? att : nil
        var out: [PLine] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, r, _, _ in
            var words: [PWord] = []
            var start = -1, rect = CGRect.null
            func close(_ end: Int) {
                guard start >= 0 else { return }
                let rg = NSRange(location: start, length: end - start)
                var size: CGFloat = 0
                if let f = fonts?.attribute(.font, at: start, effectiveRange: nil) as? NSFont { size = f.pointSize }
                if size < 1 { size = rect.height * 0.85 }
                if !rect.isNull, rect.width > 0 || rect.height > 0 { words.append(PWord(text: ns.substring(with: rg), rect: rect, size: size)) }
                start = -1; rect = .null
            }
            for k in r.location..<(r.location + r.length) {
                let c = ns.character(at: k)
                if c == 0x20 || c == 0xA0 || c == 9 || c == 0x2009 || c == 0x200B { close(k); continue }
                if start < 0 { start = k }
                let b = page.characterBounds(at: k)
                if b.width > 0, b.height > 0, b.minX.isFinite { rect = rect.isNull ? b : rect.union(b) }
            }
            close(r.location + r.length)
            guard !words.isEmpty else { return }
            var line = PLine(words: words, rect: .null, size: 0)
            if let f = fonts?.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont {
                let n = f.fontName.lowercased(); line.bold = n.contains("bold") || n.contains("black") || n.contains("heavy")
            }
            out.append(contentsOf: segment(&line))
        }
        return out
    }

    /// Splits a visual line at big horizontal gaps (columns merged into one line, table cells).
    private static func segment(_ line: inout PLine) -> [PLine] {
        func make(_ ws0: [PWord], bold: Bool, segs: Int) -> PLine {
            // Fonts without proper metrics report slivers (3 pt for a 10 pt font): grow them to the em box, baseline near the bottom.
            let ws = ws0.map { w -> PWord in
                var w = w
                if w.rect.height < w.size * 0.6, w.rect.width > w.rect.height { w.rect = CGRect(x: w.rect.minX, y: w.rect.minY - 0.2 * w.size, width: w.rect.width, height: w.size) }
                return w
            }
            var l = PLine(words: ws, rect: ws.dropFirst().reduce(ws[0].rect) { $0.union($1.rect) }, size: 0, bold: bold)
            let sizes = ws.map(\.size).sorted(); l.size = sizes[sizes.count / 2]
            l.rotated = l.rect.height > l.rect.width * 2.5 && ws.reduce(0, { $0 + $1.text.count }) >= 4 || (ws.count > 2 && ws.allSatisfy { $0.rect.height > $0.rect.width * 2 && $0.text.count > 1 })
            l.segs = segs
            return l
        }
        let ws = line.words
        let whole = make(ws, bold: line.bold, segs: 1)
        if whole.rotated || ws.count < 2 { return [whole] }
        var groups: [[PWord]] = [[ws[0]]]
        for w in ws.dropFirst() {
            let prev = groups[groups.count - 1].last!
            if w.rect.minX - prev.rect.maxX > 1.5 * max(whole.size, 6) || w.rect.maxX < prev.rect.minX - 2 { groups.append([w]) } else { groups[groups.count - 1].append(w) }
        }
        return groups.map { make($0, bold: line.bold, segs: groups.count) }
    }

    // MARK: Statistics (sampled pages)

    private static func bandKey(_ s: String) -> String {
        String(s.lowercased().map { $0.isNumber ? "#" : $0 }).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func inBand(_ l: PLine, _ box: CGRect) -> Bool { l.rect.maxY > box.maxY - 0.1 * box.height || l.rect.minY < box.minY + 0.1 * box.height }

    private func computeStats() {
        guard !statsDone else { return }
        statsDone = true
        let n = doc.pageCount
        let sample = n <= 40 ? Array(0..<n) : (0..<40).map { $0 * n / 40 }
        var sizeW: [Int: Int] = [:], keyPages: [String: Set<Int>] = [:]
        var lefts: [CGFloat] = [], rights: [CGFloat] = []
        for p in sample {
            guard let page = doc.page(at: p) else { continue }
            let box = page.bounds(for: .cropBox)
            for l in Self.rawLines(page) where !l.rotated {
                hasText = true
                if l.words.count >= 4 { sizeW[Int((l.size * 2).rounded()), default: 0] += l.text.count; lefts.append(l.rect.minX); rights.append(l.rect.maxX) }
                if inBand(l, box) { keyPages[Self.bandKey(l.text), default: []].insert(p) }
            }
        }
        if let best = sizeW.max(by: { $0.value < $1.value }) { sizeBody = CGFloat(best.key) / 2 }
        let need = max(2, Int(ceil(0.4 * Double(sample.count))))
        bandKeys = Set(keyPages.filter { $0.value.count >= need }.keys)
        if !lefts.isEmpty { lefts.sort(); rights.sort(); bodyLeft = lefts[lefts.count / 20]; bodyRight = rights[rights.count - 1 - rights.count / 20] }
        // First References heading (long documents: only in their second half).
        for p in 0..<n {
            if n > 12, p < n / 2 { continue }
            guard let s = doc.page(at: p)?.string else { continue }
            if s.split(whereSeparator: \.isNewline).contains(where: { Self.isRefHeading(String($0)) }) { refPage = p; break }
        }
        appLog("pdf[\(getpid())]: \(url.lastPathComponent): \(n) pages, body font \(sizeBody) pt, \(bandKeys.count) running header/footer pattern(s), margins \(Int(bodyLeft))..\(Int(bodyRight)), references from page \(refPage.map { "\($0 + 1)" } ?? "none")")
    }

    // MARK: Cleaning

    private static let junkBand = try! NSRegularExpression(pattern: "^\\s*(downloaded from|©|\\(c\\)|copyright|all rights reserved|https?://|doi:|www\\.|this article is protected)", options: .caseInsensitive)
    private static let junkAny = try! NSRegularExpression(pattern: "^\\s*(downloaded from|arxiv:\\s*\\d)", options: .caseInsensitive)
    private static let pageNo = try! NSRegularExpression(pattern: "^\\s*(page\\s+)?\\d+(\\s*(of|/)\\s*\\d+)?\\s*$", options: .caseInsensitive)
    private static let lone = try! NSRegularExpression(pattern: "^\\s*[\\(\\[]?\\d{1,4}[\\)\\]]?\\.?\\s*$")
    private static let captionRx = try! NSRegularExpression(pattern: "^\\s*(figure|fig\\.|table|algorithm|listing|scheme|chart)\\s*[0-9A-Z]+[.:|\\s]", options: .caseInsensitive)
    private static let citeRx = try! NSRegularExpression(pattern: "^\\[\\s*\\d+(?:\\s*[,;–\\-—]\\s*\\d+)*\\s*\\]([.,;:]*)$")
    private static func match(_ r: NSRegularExpression, _ s: String) -> Bool { r.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }
    private static func numericToken(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isNumber || ".,%$()-–+±<>=/:".contains($0) } }

    func page(_ p: Int) -> PageText {
        lock.lock(); defer { lock.unlock() }
        computeStats()
        if let c = cache[p] { return c }
        let r = clean(p)
        cache[p] = r
        return r
    }

    private func clean(_ p: Int) -> PageText {
        if let rp = refPage, p > rp { return PageText(paras: [], hitReferences: true) }
        guard let page = doc.page(at: p) else { return PageText(paras: []) }
        let box = page.bounds(for: .cropBox)
        var lines = Self.rawLines(page)
        let body = sizeBody
        lines = lines.filter { l in
            let t = l.text
            if l.rotated { return false }                                           // margin stamps (arXiv watermark), rotated captions
            if Self.match(Self.junkAny, t) { return false }
            let band = inBand(l, box)
            if band {
                if bandKeys.contains(Self.bandKey(t)) { return false }              // running header / footer
                if Self.match(Self.pageNo, t) || Self.match(Self.junkBand, t) { return false }
            }
            if Self.match(Self.lone, t) { return false }                            // page / line / equation numbers
            if l.rect.maxX < bodyLeft - 8 || l.rect.minX > bodyRight + 8 { return l.words.count > 6 }   // outside the text column (margin notes, line numbers)
            if l.size < body * 0.88 { return false }                                // footnotes, small print
            let letters = t.filter(\.isLetter).count
            if letters < t.count / 2 { return false }                               // math, rules, plot labels
            return true
        }
        // Superscript marks (footnote numbers) inside lines.
        for i in lines.indices {
            for k in lines[i].words.indices {
                let w = lines[i].words[k]
                if w.size < lines[i].size * 0.75, w.text.allSatisfy({ $0.isNumber || "*†‡,".contains($0) }) { lines[i].words[k].drop = true }
            }
            lines[i].words = lines[i].words
        }
        lines = lines.filter { !$0.kept.isEmpty }
        // Table rows: several cells, or mostly numbers.
        var tabular = Set<Int>()
        for (i, l) in lines.enumerated() {
            let toks = l.kept.map(\.text)
            let numeric = toks.filter(Self.numericToken).count
            if toks.count >= 3 && Double(numeric) >= 0.6 * Double(toks.count) { tabular.insert(i) }
        }
        // A visual row of three or more short pieces is a table row (two pieces are just two columns).
        let byY = lines.indices.sorted { lines[$0].rect.midY > lines[$1].rect.midY }
        var row: [Int] = []
        func closeRow() {
            if row.count >= 3, Double(row.reduce(0) { $0 + lines[$1].kept.count }) / Double(row.count) <= 3 { row.forEach { tabular.insert($0) } }
            row = []
        }
        for i in byY {
            if let f = row.first, abs(lines[f].rect.midY - lines[i].rect.midY) > 0.5 * lines[i].size { closeRow() }
            row.append(i)
        }
        closeRow()
        let ordered = Self.order(lines, tabular: tabular, body: body)
        var paras = Self.paragraphs(ordered.lines, tabular: ordered.tabular, body: body)
        for i in paras.indices { paras[i].page = p }
        // Citations [12] [3, 4] are not spoken.
        for i in paras.indices { Self.stripCitations(&paras[i]) }
        paras = paras.filter { !$0.lines.allSatisfy { $0.kept.isEmpty } }
        var hit = false
        if let k = paras.firstIndex(where: { $0.lines.count == 1 && Self.isRefHeading($0.lines[0].text) }) { paras = Array(paras[..<k]); hit = true }
        return PageText(paras: paras, hitReferences: hit)
    }

    private static func stripCitations(_ para: inout PPara) {
        // Flatten (line, word) positions; look for "[..." through "...]" up to 6 tokens.
        var pos: [(Int, Int)] = []
        for (i, l) in para.lines.enumerated() { for k in l.words.indices where !l.words[k].drop { pos.append((i, k)) } }
        var a = 0
        while a < pos.count {
            let t = para.lines[pos[a].0].words[pos[a].1].text
            guard t.hasPrefix("["), t.dropFirst().first?.isNumber == true || t.count == 1 else { a += 1; continue }
            var joined = "", found: Int?
            for b in a..<min(pos.count, a + 7) {
                joined += (b > a ? " " : "") + para.lines[pos[b].0].words[pos[b].1].text
                if match(citeRx, joined) { found = b; break }
                if joined.count > 40 { break }
            }
            guard let e = found else { a += 1; continue }
            let m = citeRx.firstMatch(in: joined, range: NSRange(location: 0, length: (joined as NSString).length))!
            let tail = (joined as NSString).substring(with: m.range(at: 1))
            for q in a...e { para.lines[pos[q].0].words[pos[q].1].drop = true }
            if !tail.isEmpty, a > 0 { let (li, wi) = pos[a - 1]; if !para.lines[li].words[wi].text.hasSuffix(tail) { para.lines[li].words[wi].extra += tail } }
            a = e + 1
        }
    }

    // MARK: Reading order (columns)

    static func order(_ lines: [PLine], tabular: Set<Int>, body: CGFloat) -> (lines: [PLine], tabular: Set<Int>) {
        guard lines.count > 1 else { return (lines, tabular) }
        let wide = lines.filter { $0.words.count >= 4 }
        let x0 = (wide.isEmpty ? lines : wide).map { $0.rect.minX }.min()!, x1 = (wide.isEmpty ? lines : wide).map { $0.rect.maxX }.max()!
        let W = x1 - x0
        // Gutters: x ranges not covered by narrow body-sized lines.
        var gutters: [ClosedRange<CGFloat>] = []
        if W > 200 {
            let narrow = lines.indices.filter { !tabular.contains($0) && abs(lines[$0].size - body) < body * 0.15 && lines[$0].rect.width < 0.6 * W }
            if narrow.count >= 6 {
                let nb = Int(W) + 1
                var cov = [Int](repeating: 0, count: nb)
                for i in narrow { let a = max(0, Int(lines[i].rect.minX - x0)), b = min(nb - 1, Int(lines[i].rect.maxX - x0)); if a <= b { for x in a...b { cov[x] += 1 } } }
                let mx = cov.max() ?? 0, lim = max(1, Int(0.1 * Double(mx)))
                var x = Int(0.12 * Double(W))
                while x < Int(0.88 * Double(W)) {
                    if cov[x] <= lim {
                        var e = x; while e + 1 < Int(0.88 * Double(W)), cov[e + 1] <= lim { e += 1 }
                        let a = x0 + CGFloat(x), b = x0 + CGFloat(e)
                        let left = narrow.filter { lines[$0].rect.maxX <= a + 2 }.count, right = narrow.filter { lines[$0].rect.minX >= b - 2 }.count
                        if b - a >= 8, left >= 3, right >= 3 { gutters.append(a...b) }
                        x = e + 1
                    } else { x += 1 }
                }
            }
        }
        func column(_ l: PLine) -> Int? {   // nil = spans a gutter
            for g in gutters where l.rect.minX < g.lowerBound - 1 && l.rect.maxX > g.upperBound + 1 { return nil }
            return gutters.filter { l.rect.midX > $0.upperBound }.count
        }
        let idx = lines.indices.sorted { lines[$0].rect.midY > lines[$1].rect.midY || (lines[$0].rect.midY == lines[$1].rect.midY && lines[$0].rect.minX < lines[$1].rect.minX) }
        guard !gutters.isEmpty else { return (idx.map { lines[$0] }, Set(idx.enumerated().filter { tabular.contains($0.element) }.map { $0.offset })) }
        var out: [Int] = [], buf = [[Int]](repeating: [], count: gutters.count + 1)
        func flush() { for c in buf.indices { out += buf[c]; buf[c] = [] } }
        for i in idx {
            if let c = column(lines[i]) { buf[c].append(i) } else { flush(); out.append(i) }
        }
        flush()
        return (out.map { lines[$0] }, Set(out.enumerated().filter { tabular.contains($0.element) }.map { $0.offset }))
    }

    // MARK: Paragraphs

    static func paragraphs(_ lines: [PLine], tabular: Set<Int>, body: CGFloat) -> [PPara] {
        guard !lines.isEmpty else { return [] }
        var pitches: [CGFloat] = []
        for i in 1..<lines.count {
            let d = lines[i - 1].rect.midY - lines[i].rect.midY
            if d > 0, d < 3 * lines[i].size, abs(lines[i - 1].size - lines[i].size) < 0.5 { pitches.append(d) }
        }
        pitches.sort()
        let pitch = pitches.isEmpty ? body * 1.25 : pitches[pitches.count / 2]
        let left = lines.filter { $0.words.count >= 4 }.map { $0.rect.minX }
        _ = left
        var groups: [[Int]] = []
        for i in lines.indices {
            let l = lines[i]
            guard let last = groups.last?.last else { groups.append([i]); continue }
            let p = lines[last]
            var brk = false
            let dy = p.rect.midY - l.rect.midY
            if dy < -p.size * 0.5 { brk = true }                                       // jumped up (next column)
            else if dy > pitch * 1.3 { brk = true }                                    // extra vertical gap
            if abs(p.size - l.size) > 0.5 { brk = true }                               // heading / size change
            if tabular.contains(i) != tabular.contains(last) { brk = true }
            if match(captionRx, l.text) { brk = true }
            if !brk {
                // Indented first line, or the previous line ended its sentence short of the column edge.
                let colLeft = groups.last!.map { lines[$0].rect.minX }.min()!
                let colRight = groups.last!.map { lines[$0].rect.maxX }.max()!
                if l.rect.minX > colLeft + 0.9 * l.size && l.rect.minX > p.rect.minX + 0.9 * l.size { brk = true }
                else if let ch = p.text.last, ".?!:".contains(ch), p.rect.width < 0.45 * (colRight - colLeft), l.rect.minX <= p.rect.minX + 1 { brk = true }
                else if p.bold && !l.bold { brk = true }
                else if l.rect.minX < p.rect.minX - 3 * l.size { brk = true }
            }
            if brk { groups.append([i]) } else { groups[groups.count - 1].append(i) }
        }
        var out: [PPara] = []
        for g in groups {
            let ls = g.map { lines[$0] }
            if g.allSatisfy({ tabular.contains($0) }) { continue }                       // table
            if match(captionRx, ls[0].text) { continue }                                 // figure / table caption
            let wordCount = ls.reduce(0) { $0 + $1.kept.count }
            let big = ls[0].size > body * 1.12 || (ls[0].bold && wordCount <= 12 && !(ls.last!.text.last.map { ".?!".contains($0) } ?? false))
            out.append(PPara(lines: ls, heading: big))
        }
        return out
    }
}

// MARK: Screen mapping and Preview integration

enum PDFText {
    static let preview = "com.apple.Preview"
    static var active = false                                   // last fetch for Preview came from a file
    private static var models: [String: PDFModel] = [:]
    private static let lock = NSLock()
    private static var loggedNoFile = false
    private static var triedScript = Set<String>()

    // MARK: document

    static func model(for t: ReadTarget) -> PDFModel? {
        guard let url = documentURL(t) else { return nil }
        lock.lock(); defer { lock.unlock() }
        let mt = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(mt)"
        if let m = models[key] { return m }
        guard url.pathExtension.lowercased() == "pdf" || PDFDocument(url: url) != nil, let m = PDFModel(url: url) else { return nil }
        models = models.filter { $0.key.hasPrefix(url.path + "|") == false }
        models[key] = m
        appLog("pdf[\(getpid())]: opened \(url.lastPathComponent) (\(m.pageCount) pages)")
        return m
    }

    static func axWindow(_ t: ReadTarget) -> AXUIElement? {
        let app = AXUIElementCreateApplication(t.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        var wl = (v as? [AXUIElement]) ?? []
        if wl.isEmpty {   // windows on another Space are not listed: fall back to the main / focused window
            for a in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                var w: CFTypeRef?
                if AXUIElementCopyAttributeValue(app, a as CFString, &w) == .success, let w, CFGetTypeID(w) == AXUIElementGetTypeID() { wl.append(w as! AXUIElement) }
            }
        }
        let ws = wl
        guard err == .success else { appLog("pdf[\(getpid())]: AXWindows failed err=\(err.rawValue)"); return nil }
        func base(_ s: String) -> String { s.components(separatedBy: " \u{2013} ").first ?? s }   // "name.pdf – Page 3 of 9": the page changes
        func title(_ w: AXUIElement) -> String? { var x: CFTypeRef?; return AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &x) == .success ? x as? String : nil }
        if ProcessInfo.processInfo.environment["READALOUD_PDF_DEBUG"] != nil { appLog("pdf[\(getpid())]: AX windows: " + ws.map { "'\(title($0) ?? "nil")' \(String(describing: frame($0)))" }.joined(separator: " | ")) }
        if let tt = t.title, !tt.isEmpty, let w = ws.first(where: { title($0).map { base($0) == base(tt) } ?? false }) { return w }
        let byFrame = ws.first { frame($0).map { abs($0.minX - t.frame.minX) < 3 && abs($0.minY - t.frame.minY) < 3 && abs($0.width - t.frame.width) < 3 } ?? false }
        return byFrame ?? (ws.count == 1 ? ws.first : nil)
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, "AXFrame" as CFString, &v) == .success, let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &r) ? r : nil
    }

    static func documentURL(_ t: ReadTarget) -> URL? {
        guard AXTextSource.isTrusted(prompt: false) else { return nil }
        let aw = axWindow(t)
        if aw == nil { appLog("pdf[\(getpid())]: no AX window matches '\(t.title ?? "?")' frame \(t.frame)") }
        if let w = aw {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXDocumentAttribute as CFString, &v) != .success { appLog("pdf[\(getpid())]: window has no AXDocument (title \(t.title ?? "?"))") }
            if AXUIElementCopyAttributeValue(w, kAXDocumentAttribute as CFString, &v) == .success, let s = v as? String, let u = URL(string: s), u.isFileURL { return u } else { appLog("pdf[\(getpid())]: AXDocument value \(String(describing: v))") }
        }
        // Fallback (once per window title): Preview's own idea of the document's path.
        guard let name = t.title?.components(separatedBy: " \u{2013} ").first, !name.isEmpty, triedScript.insert(name).inserted else { return nil }
        var path: String?
        DispatchQueue.main.sync {
            let src = "tell application \"Preview\" to get POSIX path of (path of document \"\(name.replacingOccurrences(of: "\"", with: ""))\")"
            path = NSAppleScript(source: src)?.executeAndReturnError(nil).stringValue
        }
        return path.map { URL(fileURLWithPath: $0) }
    }

    // MARK: page frames

    struct Layout { var frames: [CGRect]; var clip: CGRect }

    /// On-screen frames of the document's pages (AXPage elements, in document order) and the visible part of their scroll area.
    static func layout(_ t: ReadTarget, pages: Int) -> Layout? {
        guard let w = axWindow(t) else { return nil }
        var best: (pages: [CGRect], clip: CGRect)?
        var budget = 3000
        func walk(_ e: AXUIElement, _ depth: Int, scroll: CGRect?) {
            guard depth < 8, budget > 0 else { return }
            var rv: CFTypeRef?, kv: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kv)
            guard let kids = kv as? [AXUIElement] else { return }
            var mine: [CGRect] = []
            for k in kids {
                budget -= 1
                AXUIElementCopyAttributeValue(k, kAXRoleAttribute as CFString, &rv)
                let role = rv as? String
                if role == "AXPage" { if let f = frame(k) { mine.append(f) } }
                else { walk(k, depth + 1, scroll: role == "AXScrollArea" ? frame(k) : scroll) }
            }
            if !mine.isEmpty, let sc = scroll, mine.count > (best?.pages.count ?? 0) || (mine.count == best?.pages.count && mine[0].width > (best?.pages[0].width ?? 0)) { best = (mine, sc) }
        }
        walk(w, 0, scroll: nil)
        guard let b = best, b.pages.count == pages else { if let b = best { appLog("pdf[\(getpid())]: \(b.pages.count) AX pages vs \(pages) in the file; using screen text") }; return nil }
        let wf = frame(w) ?? t.frame
        return Layout(frames: b.pages, clip: b.clip.intersection(wf))
    }

    /// PDF page space -> screen (top-left origin), honouring the page's stored rotation.
    static func map(_ r: CGRect, page: PDFPage, frame f: CGRect) -> CGRect {
        let box = page.bounds(for: .cropBox)
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let u = (x - box.minX) / box.width, v = (y - box.minY) / box.height
            switch ((page.rotation % 360) + 360) % 360 {
            case 90: return CGPoint(x: f.minX + v * f.width, y: f.minY + u * f.height)
            case 180: return CGPoint(x: f.minX + (1 - u) * f.width, y: f.minY + v * f.height)
            case 270: return CGPoint(x: f.minX + (1 - v) * f.width, y: f.minY + (1 - u) * f.height)
            default: return CGPoint(x: f.minX + u * f.width, y: f.minY + (1 - v) * f.height)
            }
        }
        let a = pt(r.minX, r.minY), b = pt(r.maxX, r.maxY)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    // MARK: Chunk

    enum Result { case chunk(Chunk), empty(String), unavailable }

    static func isCandidate(_ t: ReadTarget) -> Bool { t.bundleID == preview && ProcessInfo.processInfo.environment["READALOUD_NO_PDF_FILE"] == nil }

    /// Position fingerprint: first visible page and where its top edge is.
    static func fingerprint(_ t: ReadTarget) -> Fingerprint? {
        guard active, isCandidate(t), let m = model(for: t), let lay = layout(t, pages: m.pageCount) else { return nil }
        return Fingerprint(pixels: nil, text: tag(lay))
    }

    static func tag(_ lay: Layout) -> String {
        guard let i = lay.frames.firstIndex(where: { $0.maxY > lay.clip.minY + 2 && $0.minY < lay.clip.maxY - 2 }) else { return "pdf|none" }
        return "pdf|\(i)|\(Int(lay.frames[i].minY.rounded()))"
    }

    // The reading position is a cursor in reading order (page, line index within the page's cleaned lines). A fresh read (start, user move)
    // begins at the first visible line; after our own page turn the next chunk continues right after the last queued line, so columns and
    // zoomed-in pages are read in order whatever the scroll position is.
    static var committed: (path: String, page: Int, idx: Int)?
    static var advance = false
    static var curPath = ""

    /// Called when a chunk is queued (Reader.register).
    static func commit(_ c: Chunk) {
        guard let e = c.pdfEnd, e.count == 2 else { return }
        committed = (curPath, e[0], e[1]); advance = false
    }

    private typealias Item = (page: Int, para: Int, line: PLine)

    private static func flat(_ pt: PageText) -> [Item] {
        var out: [Item] = []
        for (pi, para) in pt.paras.enumerated() { for l in para.lines { out.append((para.page, pi, l)) } }
        return out
    }

    /// `count` lines in reading order from (page, idx), then on to the end of the sentence (at most 8 more lines).
    private static func gather(_ m: PDFModel, from: (Int, Int), count: Int, finishSentence: Bool) -> (items: [Item], end: (Int, Int)?, refs: Bool) {
        var out: [Item] = [], p = from.0, idx = from.1, refs = false, end: (Int, Int)?
        var extra = 0
        while p < m.pageCount {
            let pt = m.page(p), fl = flat(pt)
            while idx < fl.count {
                if out.count >= count {
                    guard finishSentence, extra < 8, let last = out.last?.line.text.last, !".?!:\"\u{201D}\u{2019}".contains(last) else { return (out, end, false) }
                    extra += 1
                }
                out.append(fl[idx]); end = (p, idx); idx += 1
            }
            if pt.hitReferences { refs = true; break }
            p += 1; idx = 0
        }
        return (out, end, refs)
    }

    static func chunk(_ t: ReadTarget, peek: Bool = false) -> Result {
        guard isCandidate(t) else { active = false; return .unavailable }
        guard let m = model(for: t) else { if active || !loggedNoFile { appLog("pdf[\(getpid())]: no readable file for this Preview window; using screen text") }; loggedNoFile = true; active = false; return .unavailable }
        loggedNoFile = false
        guard let lay = layout(t, pages: m.pageCount) else { appLog("pdf[\(getpid())]: page frames not available; using screen text"); active = false; return .unavailable }
        let clip = lay.clip
        guard clip.width > 10, clip.height > 10 else { active = false; return .unavailable }
        let pv = lay.frames.indices.filter { lay.frames[$0].maxY > clip.minY && lay.frames[$0].minY < clip.maxY && lay.frames[$0].maxX > clip.minX && lay.frames[$0].minX < clip.maxX }
        guard let firstVis = pv.first else { active = false; return .unavailable }
        func pdfPage(_ p: Int) -> PDFPage { m.doc.page(at: p)! }
        func screen(_ l: PLine, _ p: Int) -> CGRect { map(l.rect, page: pdfPage(p), frame: lay.frames[p]) }
        func visible(_ r: CGRect) -> Bool { let o = r.intersection(clip); return !o.isNull && o.height >= r.height * 0.5 && o.width >= r.width * 0.3 }
        // How many lines are on screen, and which comes first in reading order.
        var vis = 0, first: (Int, Int)?
        for p in pv {
            for (i, it) in flat(m.page(p)).enumerated() where visible(screen(it.line, p)) { vis += 1; if first == nil { first = (p, i) } }
        }
        var from = first ?? (firstVis, 0)
        if peek || advance, let c = committed, c.path == m.url.path { from = (c.page, c.idx + 1) }
        let g = gather(m, from: from, count: min(max(vis, 14), 70), finishSentence: !peek)
        active = true
        if g.items.isEmpty { return .empty(g.refs || m.refPage != nil ? "End of document (references)" : "End of document") }
        // Paragraphs: consecutive lines of one source paragraph, merged across breaks that continue a sentence.
        var paras: [String] = [], frames: [CGRect?] = [], words: [SourceWord] = []
        var cur = "", curFrame = CGRect.null, curHeading = false, pendingHyphen = false
        func flush() { if !cur.isEmpty { paras.append(cur); frames.append(curFrame.isNull ? nil : curFrame) }; cur = ""; curFrame = .null }
        var lastKey = (-1, -1)
        for it in g.items {
            let key = (it.page, it.para)
            let heading = m.page(it.page).paras[it.para].heading
            let sr = screen(it.line, it.page)
            if key != lastKey {
                if !cur.isEmpty {
                    let prevEnd = cur.last!
                    let firstCh = it.line.text.first
                    let cont = !".?!\u{2026}\"\u{201D}\u{2019}):;".contains(prevEnd) && firstCh?.isLowercase == true && !curHeading && !heading
                    if !cont { flush() }
                }
                curHeading = heading; lastKey = key
            }
            var firstWord = true
            for w in it.line.kept {
                let n = WordMapper.norm(w.text)
                let txt = (w.text + w.extra).replacingOccurrences(of: "\u{FB01}", with: "fi").replacingOccurrences(of: "\u{FB02}", with: "fl")
                    .replacingOccurrences(of: "\u{FB00}", with: "ff").replacingOccurrences(of: "\u{FB03}", with: "ffi").replacingOccurrences(of: "\u{FB04}", with: "ffl")
                if !n.isEmpty { words.append(SourceWord(norm: n, rect: map(w.rect, page: pdfPage(it.page), frame: lay.frames[it.page]))) }
                if firstWord, pendingHyphen, let c = txt.first, c.isLowercase, !cur.isEmpty {
                    cur.removeLast(); cur += txt; pendingHyphen = false; firstWord = false; continue
                }
                pendingHyphen = false; firstWord = false
                cur += (cur.isEmpty ? "" : " ") + txt
            }
            curFrame = curFrame.union(sr)
            if let c = cur.last, c == "-" || c == "\u{2010}" || c == "\u{AD}", cur.count >= 3, cur.dropLast().last?.isLetter == true { pendingHyphen = true }
        }
        flush()
        var c = Chunk(paras: paras, frames: frames, source: "ax", words: words, win: t.frame)
        c.tag = tag(lay)
        if let e = g.end { c.pdfEnd = [e.0, e.1] }
        if !peek { curPath = m.url.path }
        return .chunk(c)
    }

    /// Text just after what is already queued (for look-ahead synthesis).
    static func peekNext(_ t: ReadTarget) -> [String]? {
        guard case .chunk(let ch) = chunk(t, peek: true) else { return nil }
        let n = ch.paras.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
        return n >= 15 ? ch.paras : nil
    }

    /// Debug: `--pdf-dump file.pdf` prints what would be spoken, page by page.
    static func dump(_ path: String) {
        guard let m = PDFModel(url: URL(fileURLWithPath: path)) else { print("cannot open"); return }
        for p in 0..<m.pageCount {
            if ProcessInfo.processInfo.environment["PDF_RAW"] != nil, let pg = m.doc.page(at: p) {
                for l in PDFModel.rawLines(pg) { print("RAW [\(Int(l.rect.minX)),\(Int(l.rect.minY)) \(Int(l.rect.width))x\(Int(l.rect.height))] sz=\(l.size) segs=\(l.segs) rot=\(l.rotated) \(l.text)")
                    if ProcessInfo.processInfo.environment["PDF_RAW"] == "2" { print("    " + l.words.map { "\($0.text)@\(Int($0.rect.minX))-\(Int($0.rect.maxX))" }.joined(separator: " ")) } }
            }
            let pt = m.page(p)
            print("--- page \(p + 1)\(pt.hitReferences ? " (references start)" : "")")
            for para in pt.paras { print((para.heading ? "[H] " : "") + para.lines.map(\.text).joined(separator: " ")) }
        }
    }
}
