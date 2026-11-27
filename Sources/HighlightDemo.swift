import AppKit

/// Hidden test harness: `--demo-highlight [dark] [fast]` opens a window with a short paragraph and walks the highlight
/// overlay over its words (one every ~300 ms), then exits. Logs the window frame (global, top-left) for screenshots.
enum HighlightDemo {
    private static let text = "Read Aloud follows along as it speaks, gliding softly from one word to the next. "
        + "A new sentence fades in beneath it, and long lines wrap onto the next row. "
        + "The pill stretches to meet longer words."

    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.contains("--demo-highlight") else { return }
        let dark = args.contains("dark"), step = args.contains("fast") ? 0.12 : 0.3
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { start(dark: dark, step: step) }
    }

    private static func start(dark: Bool, step: Double) {
        guard let primary = NSScreen.screens.first else { return }
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let win = NSWindow(contentRect: NSRect(x: 200, y: primary.frame.height - 520, width: 420, height: 260),
                           styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "RA-HighlightDemo"
        win.isReleasedWhenClosed = false
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 260))
        tv.isEditable = false; tv.isSelectable = false
        tv.font = .systemFont(ofSize: 18)
        tv.textContainerInset = NSSize(width: 20, height: 20)
        tv.string = text
        tv.drawsBackground = true; tv.backgroundColor = .textBackgroundColor; tv.textColor = .labelColor
        win.contentView = tv
        win.level = .floating
        win.orderFrontRegardless()
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)

        let wf = win.frame
        let g = CGRect(x: wf.minX, y: primary.frame.height - wf.maxY, width: wf.width, height: wf.height)
        appLog("demo-highlight frame=\(Int(g.minX)),\(Int(g.minY)),\(Int(g.width)),\(Int(g.height)) dark=\(dark) windowID=\(win.windowNumber)")

        func rect(_ r: NSRange) -> CGRect {
            let lm = tv.layoutManager!, tc = tv.textContainer!
            var b = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil), in: tc)
            b.origin.x += tv.textContainerOrigin.x; b.origin.y += tv.textContainerOrigin.y
            let s = win.convertToScreen(tv.convert(b, to: nil))      // global, bottom-left
            return CGRect(x: s.minX, y: primary.frame.height - s.maxY, width: s.width, height: s.height)
        }

        // Sentences and their words.
        let ns = text as NSString
        var sentences: [NSRange] = []
        var from = 0
        while from < ns.length {
            let e = ns.range(of: ". ", range: NSRange(location: from, length: ns.length - from))
            let end = e.location == NSNotFound ? ns.length : e.location + 1
            sentences.append(NSRange(location: from, length: end - from))
            from = e.location == NSNotFound ? ns.length : end + 1
        }
        var steps: [(sentence: Int, loc: Int)] = []
        for (si, sr) in sentences.enumerated() {
            for t in WordMapper.tokenize(ns.substring(with: sr)) where !t.norm.isEmpty { steps.append((si, t.range.location)) }
        }

        let hl = Highlight.shared
        hl.debugActivate()
        var current = -1
        for (i, st) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 + Double(i) * step) {
                if st.sentence != current {
                    current = st.sentence
                    let sr = sentences[current], str = ns.substring(with: sr)
                    let words = WordMapper.tokenize(str).filter { !$0.norm.isEmpty }.map {
                        SourceWord(norm: $0.norm, rect: rect(NSRange(location: sr.location + $0.range.location, length: $0.range.length)))
                    }
                    hl.begin(id: current, sentence: str, words: words, win: g, windowID: CGWindowID(win.windowNumber), frame: nil)
                }
                hl.debugSetWord(st.loc)
                appLog("demo-highlight step \(i) sentence=\(st.sentence)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 + Double(steps.count) * step + 0.9) {
            hl.clear()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { appLog("demo-highlight done"); exit(0) }
        }
    }
}
