import Foundation
import NaturalLanguage

/// Sentence splitting and speech clean-up: quotes stay joined to their speaker tag, ellipses are pauses rather than words.
extension Speaker {
    static func split(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var ranges: [Range<String.Index>] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range]
            guard let a = s.firstIndex(where: { !$0.isWhitespace }), let z = s.lastIndex(where: { !$0.isWhitespace }) else { return true }
            let r = a..<s.index(after: z)
            if let last = ranges.last, joinsPrevious(String(text[last]), String(text[r])) { ranges[ranges.count - 1] = last.lowerBound..<r.upperBound }
            else { ranges.append(r) }
            return true
        }
        return ranges.map { String(text[$0]) }
    }

    private static let closers = Set("\"\u{201D}\u{2019}'\u{00BB})]")
    private static let openers = "\"\u{201C}\u{2018}'(\u{00AB}"
    private static let tagVerbs = "said|says|say|asked|asks|ask|replied|replies|reply|answered|answers|shouted|shouts|yelled|cried|called|whispered|whispers|murmured|muttered|exclaimed|added|continued|began|suggested|demanded|wondered|insisted|snapped|sighed|laughed|growled|barked|declared|announced|responded|remarked|thought|explained|offered|urged|pleaded|stammered|breathed|screamed|sobbed|hissed|interrupted|warned|retorted|agreed|admitted|observed|noted"
    private static let tagPattern = try! NSRegularExpression(
        pattern: "^(?:I|he|she|they|we|it|you|[A-Z][a-z]+(?:\\s+[A-Z][a-z]+)?|(?:the|his|her|their)\\s+[a-z]+)\\s+(?:[a-z]+ly\\s+)?(?:\(tagVerbs))\\b")

    /// True when the tokenizer split sentence `a` from `b` at a point that is really mid-sentence: a quote closed by , ? ! followed by a
    /// speaker tag (lowercase continuation, or pronoun/name + said-type verb), or an ellipsis followed by a lowercase word or "I".
    static func joinsPrevious(_ a: String, _ b: String) -> Bool {
        guard let nb = b.first(where: { !openers.contains($0) }) else { return false }
        var t = Substring(a)
        while let c = t.last, closers.contains(c) { t = t.dropLast() }
        let closedQuote = t.count < a.count
        guard let last = t.last else { return false }
        if last == "\u{2026}" || t.hasSuffix("...") || t.hasSuffix(". .") {
            return nb.isLowercase || b.hasPrefix("I ") || b.hasPrefix("I'") || b.hasPrefix("I\u{2019}") || b.hasPrefix("I,")
        }
        guard closedQuote, ",?!".contains(last) else { return false }
        if let f = b.first, "\"\u{201C}".contains(f) { return false }
        if nb.isLowercase { return true }
        return tagPattern.firstMatch(in: b, range: NSRange(b.startIndex..., in: b)) != nil
    }

    /// Length-preserving clean-up (UTF-16 offsets must stay valid for highlighting): whitespace/newlines and curly quotes become plain ones,
    /// and ellipses ("...", "\u{2026}", ". . .") are never spoken: a mid-sentence one becomes a comma (short pause), a trailing one a period,
    /// a leading one nothing; the other characters of the run become spaces.
    static func speakable(_ s: String) -> String {
        var u = Array(s.unicodeScalars)
        func isDot(_ c: Unicode.Scalar) -> Bool { c == "." || c.value == 0x2026 }
        func isGap(_ c: Unicode.Scalar) -> Bool { c == " " || c.value == 0x00A0 || c == "\n" || c == "\t" }
        let quoteLike = Set("\"'\u{2018}\u{2019}\u{201C}\u{201D})]([".unicodeScalars)
        let punct = Set(",;:.!?\u{2014}\u{2013}".unicodeScalars)
        var i = 0
        while i < u.count {
            guard isDot(u[i]) else { i += 1; continue }
            var j = i, dots = 0, end = i
            while j < u.count {
                if isDot(u[j]) { dots += u[j].value == 0x2026 ? 3 : 1; end = j; j += 1 }
                else if isGap(u[j]), j + 1 < u.count, isDot(u[j + 1]) { j += 1 }
                else { break }
            }
            guard dots >= 3 else { i = end + 1; continue }
            var before = i - 1
            while before >= 0, isGap(u[before]) { before -= 1 }
            var after = end + 1
            while after < u.count, isGap(u[after]) || quoteLike.contains(u[after]) { after += 1 }
            var k = before
            while k >= 0, isGap(u[k]) || quoteLike.contains(u[k]) { k -= 1 }
            let atStart = k < 0, atEnd = after >= u.count
            let punctNear = (before >= 0 && punct.contains(u[before])) || (!atEnd && punct.contains(u[after]))
            for m in i...end { u[m] = " " }
            if atEnd && !atStart { u[i] = "." }
            else if !atStart && !atEnd && !punctNear { u[i] = "," }
            i = end + 1
        }
        var out = String.UnicodeScalarView()
        for c in u {
            switch c.value {
            case 0x2018, 0x2019: out.append("'")
            case 0x201C, 0x201D: out.append("\"")
            case 0x00A0, 0x0009, 0x000A, 0x000D, 0x2028, 0x2029: out.append(" ")
            case 0x00AD: out.append("\u{200B}")   // soft hyphen -> zero-width space (same length, silent)
            default: out.append(c)
            }
        }
        return String(out)
    }
}
