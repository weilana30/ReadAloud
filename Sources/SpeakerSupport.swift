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

    /// 1.0x = Default rate; above 1 scales linearly toward Max (reached at 2.5x), below 1 linearly toward the midpoint of Min and Default at 0.5x (Min itself is unusably slow).
    static func rate(forSpeed m: Double) -> Float {
        let d = Double(AVSpeechUtteranceDefaultSpeechRate), mx = Double(AVSpeechUtteranceMaximumSpeechRate)
        let mn = Double(AVSpeechUtteranceMinimumSpeechRate)
        let r = m >= 1 ? d + (mx - d) * (m - 1) / 1.5 : d - (d - (mn + d) / 2) * (1 - m) / 0.5
        return Float(min(mx, max(mn, r)))
    }

}
