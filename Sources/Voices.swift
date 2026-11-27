import Foundation

/// Curates Speaker's voice list down to a handful of decent English voices.
enum VoiceCuration {
    static let excludedNames: Set<String> = [
        "Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos", "Good News", "Jester", "Organ",
        "Superstar", "Trinoids", "Whisper", "Wobble", "Zarvox", "Junior", "Ralph", "Kathy", "Fred",
        "Flo", "Grandma", "Grandpa", "Eddy", "Reed", "Rocko", "Sandy", "Shelley"]
    static let localeOrder = ["en-US", "en-GB", "en-AU", "en-IE", "en-ZA", "en-IN"]
    static let preferredNames = ["Heart", "Bella", "Michael", "Emma", "Ava", "Zoe", "Evan", "Nathan", "Joelle", "Noelle", "Tom", "Allison", "Susan", "Samantha", "Alex",
                                 "Daniel", "Karen", "Moira", "Serena", "Kate", "Oliver", "Jamie", "Matilda", "Lee"]

    /// "Ava (Premium)" -> "Ava"
    static func baseName(_ v: VoiceInfo) -> String {
        v.name.split(separator: "(").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? v.name
    }

    static func label(_ v: VoiceInfo) -> String { "\(baseName(v)) · \(v.quality == "Default" ? "Standard" : v.quality)" }   // "Heart · Kokoro", "Ryan · Qwen"

    static func isCandidate(_ v: VoiceInfo) -> Bool {
        let id = v.id.lowercased()
        return v.language.hasPrefix("en") && !excludedNames.contains(baseName(v))
            && !id.contains("speech.synthesis") && !id.contains("eloquence")
    }

    private static func score(_ v: VoiceInfo) -> Int {
        let loc = localeOrder.firstIndex(of: v.language.replacingOccurrences(of: "_", with: "-")).map { 10 - $0 } ?? 0
        let nm = preferredNames.firstIndex(of: baseName(v)).map { 30 - $0 } ?? 0
        return v.qualityRank * 1000 + loc * 40 + nm
    }

    /// All candidates, best first (one entry per name, best quality wins).
    static func ranked(_ all: [VoiceInfo]) -> [VoiceInfo] {
        var seen = Set<String>()
        return all.filter(isCandidate).sorted { score($0) > score($1) }.filter { seen.insert(baseName($0)).inserted }
    }

    /// Top 5; the selected voice always appears (replacing #5) when it is a candidate.
    static func top(_ all: [VoiceInfo], selected: String, limit: Int = 5) -> [VoiceInfo] {
        let r = ranked(all)
        var t = Array(r.prefix(limit))
        if !t.contains(where: { $0.id == selected }), let s = r.first(where: { $0.id == selected }) {
            if t.count == limit { t.removeLast() }
            t.append(s)
        }
        return t
    }
}
