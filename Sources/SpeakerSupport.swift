import AVFoundation
import NaturalLanguage

struct VoiceInfo: Identifiable {
    let id: String
    let name: String
    let language: String      // e.g. "en-US"
    let quality: String       // Default / Enhanced / Premium
    let qualityRank: Int
}

struct VoiceGroup: Identifiable {
    let language: String
    let title: String
    let voices: [VoiceInfo]
    var id: String { language }
}

struct SpeakItem { let text: String; let paragraph: Int }

extension Speaker {
    static func installedVoices() -> [VoiceInfo] {
        var out = AVSpeechSynthesisVoice.speechVoices().map { v in
            VoiceInfo(id: v.identifier, name: v.name, language: v.language,
                      quality: Self.qualityLabel(v.quality), qualityRank: v.quality.rawValue)
        }
        #if KOKORO
        if KokoroEngine.isAvailable {   // on-device neural voices, ranked above every Apple quality tier
            out += KokoroEngine.voices.map { VoiceInfo(id: "kokoro:\($0.id)", name: $0.name, language: $0.id == 21 ? "en-GB" : "en-US", quality: "Natural", qualityRank: 4) }
        }
        #endif
        return out
    }

    static func qualityLabel(_ q: AVSpeechSynthesisVoiceQuality) -> String {
        switch q {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return "Default"
        }
    }

    static func split(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var out: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { out.append(s) }
            return true
        }
        return out
    }

    /// Length-preserving clean-up (UTF-16 offsets must stay valid for highlighting): whitespace/newlines and curly quotes become plain ones.
    static func speakable(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for c in s.unicodeScalars {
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

    /// Kokoro first-clause split. Synthesis runs at ~0.65x real time, so a long first piece delays the start and a long second piece
    /// stalls mid-sentence. The sentence is cut into a short lead (up to the first comma/semicolon/colon/dash if that is 4-6 words in,
    /// else 4 words) followed by pieces growing ~1.5x each (cut at clause punctuation when close), so every piece is ready before the
    /// previous one has finished playing. nil for sentences under 10 words.
    static func leadChunks(_ t: String) -> [String]? {
        let words = t.split(whereSeparator: \.isWhitespace)
        guard words.count >= 10 else { return nil }
        func clause(_ w: Substring) -> Bool { if let c = w.last, ",;:\u{2014}\u{2013}".contains(c) { return true }; return w == "-" }
        func chars(_ a: Int, _ b: Int) -> Int { words[a..<b].reduce(0) { $0 + $1.count + 1 } }
        var cut = 4
        for j in 3..<6 where clause(words[j]) { cut = j + 1; break }
        var out: [String] = [], i = 0, target = Double(chars(0, cut))
        while i < words.count {
            if i > 0 {
                target *= 1.5
                var j = i
                while j < words.count, Double(chars(i, j)) < target { j += 1 }
                // prefer ending on clause punctuation when within +-25% of the target length
                if let k = (i..<j).last(where: { clause(words[$0]) && Double(chars(i, $0 + 1)) >= target * 0.75 }) { j = k + 1 }
                cut = j
            }
            if words.count - cut < 3 { cut = words.count }
            out.append(String(t[words[i].startIndex..<words[cut - 1].endIndex]))
            i = cut
        }
        return out.count > 1 ? out : nil
    }

    /// 1.0x = Default rate; above 1 scales linearly toward Max (reached at 2.5x), below 1 linearly toward the midpoint of Min and Default at 0.5x (Min itself is unusably slow).
    static func rate(forSpeed m: Double) -> Float {
        let d = Double(AVSpeechUtteranceDefaultSpeechRate), mx = Double(AVSpeechUtteranceMaximumSpeechRate)
        let mn = Double(AVSpeechUtteranceMinimumSpeechRate)
        let r = m >= 1 ? d + (mx - d) * (m - 1) / 1.5 : d - (d - (mn + d) / 2) * (1 - m) / 0.5
        return Float(min(mx, max(mn, r)))
    }

}
