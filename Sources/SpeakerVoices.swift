import AVFoundation

extension Speaker {
    /// Saved voice if still offered, else Kokoro Heart, else the best English Apple voice (only when no neural engine is installed).
    static func initialVoice(saved: String?, all: [VoiceInfo]) -> String {
        if let saved, all.contains(where: { $0.id == saved }) { return saved }
        if all.contains(where: { $0.id == "kokoro:3" }) { return "kokoro:3" }
        func score(_ v: VoiceInfo) -> [Int] {
            [v.qualityRank, v.language == "en-US" ? 1 : 0, v.id.hasPrefix("com.apple.voice.") || v.id.contains("siri") ? 1 : 0, v.name == "Samantha" ? 1 : 0]
        }
        let best = all.filter { $0.language.hasPrefix("en") }.max { score($0).lexicographicallyPrecedes(score($1)) }
        return best?.id ?? all.first?.id ?? ""
    }

    /// Re-reads the installed voices (new downloads show up without relaunching) and, once, upgrades a Standard saved voice to the best natural one.
    func reloadVoices(reason: String) {
        let all = Self.installedVoices()
        let neural = all.contains { $0.id.hasPrefix("kokoro:") || $0.id.hasPrefix("mlx:") }
        // Neural engines keep their declared order in one group; Apple voices: English first, then by language, best quality first.
        let sorted = neural ? all : all.sorted {
            let e0 = $0.language.hasPrefix("en"), e1 = $1.language.hasPrefix("en")
            if e0 != e1 { return e0 }
            if $0.language != $1.language { return $0.language < $1.language }
            if $0.qualityRank != $1.qualityRank { return $0.qualityRank > $1.qualityRank }
            return $0.name < $1.name
        }
        let groups = neural ? [VoiceGroup(language: "en-US", title: "English", voices: sorted)] : Dictionary(grouping: sorted, by: \.language).map { lang, vs in
            VoiceGroup(language: lang, title: Locale.current.localizedString(forIdentifier: lang) ?? lang, voices: vs)
        }.sorted {
            let e0 = $0.language.hasPrefix("en"), e1 = $1.language.hasPrefix("en")
            if e0 != e1 { return e0 }
            if e0 && (($0.language == "en-US") != ($1.language == "en-US")) { return $0.language == "en-US" }
            return $0.language < $1.language
        }
        if sorted.map(\.id) != voices.map(\.id) { voices = sorted; voiceGroups = groups }
        log("voices (\(reason)): \(sorted.count) offered: " + sorted.map(VoiceCuration.label).joined(separator: ", "))
        let d = UserDefaults.standard
        if !d.bool(forKey: Self.autoUpgradedKey), !neural, let cur = sorted.first(where: { $0.id == voiceID }), cur.qualityRank < 2,
           let best = VoiceCuration.ranked(sorted).first, best.qualityRank >= 2 {
            d.set(true, forKey: Self.autoUpgradedKey)
            voiceID = best.id
            log("auto-upgraded voice \(cur.name) -> \(best.name) [\(best.quality)]")
        }
    }
}
