import AppKit

/// `--selftest-text`: checks sentence segmentation (quotes joined to speaker tags, ellipses not splitting) and that no ellipsis character
/// or "dot" word reaches the TTS input, with offsets (UTF-16 length) unchanged.
enum SelfTestText {
    static func run() {
        let cases: [(String, [String])] = [
            ("\"Because someone is always out there,\" he said, \"and they're counting on me.\" Then he left.",
             ["\"Because someone is always out there,\" he said, \"and they're counting on me.\"", "Then he left."]),
            ("\"Is it a question?\" I say. Next.", ["\"Is it a question?\" I say.", "Next."]),
            ("\"Wait!\" she shouted. \"Hello,\" he said. Done.", ["\"Wait!\" she shouted.", "\"Hello,\" he said.", "Done."]),
            ("\u{201C}Is it?\u{201D} Mary asked. \u{201C}Yes!\u{201D} John said. Then went.", ["\u{201C}Is it?\u{201D} Mary asked.", "\u{201C}Yes!\u{201D} John said.", "Then went."]),
            ("\u{2018}Nested \u{201C}quote\u{201D} here,\u{2019} she said. He said, \u{201C}Go.\u{201D} Then went.", ["\u{2018}Nested \u{201C}quote\u{201D} here,\u{2019} she said.", "He said, \u{201C}Go.\u{201D}", "Then went."]),
            ("\"Stop!\" He ran. \"Go.\" \"Now.\"", ["\"Stop!\"", "He ran.", "\"Go.\"", "\"Now.\""]),
            ("Well... I don't know. He waited... and then left... Then silence...", ["Well... I don't know.", "He waited... and then left...", "Then silence..."]),
            ("He waited\u{2026} and left. She stayed . . . Nothing. The end. . . .", ["He waited\u{2026} and left.", "She stayed . . .", "Nothing.", "The end. . . ."]),
        ]
        var fails: [String] = []
        for (input, want) in cases {
            let got = Speaker.split(input)
            if got != want { fails.append("split: \(input)\n    got  \(got)\n    want \(want)") }
            for s in got {
                let t = Speaker.speakable(s)
                if t.utf16.count != s.utf16.count { fails.append("length changed: \(s)") }
                if t.contains("\u{2026}") || t.contains("..") || t.lowercased().contains("dot") { fails.append("ellipsis reached TTS: \(t)") }
            }
        }
        let sp: [(String, String)] = [("Well... I know", "Well,   I know"), ("Then silence...", "Then silence.  "), ("\"I don't know...\" he said.", "\"I don't know,  \" he said."),
                                      ("a \u{2026} b", "a , b"), ("wait. . . what", "wait,     what"), ("...and so", "   and so")]
        for (i, o) in sp where Speaker.speakable(i) != o { fails.append("speakable: \"\(i)\" -> \"\(Speaker.speakable(i))\" want \"\(o)\"") }
        appLog("selftest-text: \(fails.isEmpty ? "PASS" : "FAIL") cases=\(cases.count + sp.count)" + (fails.isEmpty ? "" : "\n  " + fails.joined(separator: "\n  ")))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(fails.isEmpty ? 0 : 1) }
    }
}
