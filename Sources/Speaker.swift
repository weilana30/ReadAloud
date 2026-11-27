import AVFoundation
import NaturalLanguage
import os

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

final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let voiceKey = "voiceIdentifier"
    static let speedKey = "speed"

    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var currentIndex = 0
    @Published private(set) var sentenceCount = 0
    @Published private(set) var currentSentence = ""
    @Published private(set) var currentWordRange: NSRange?   // within currentSentence

    @Published var voiceID: String { didSet { UserDefaults.standard.set(voiceID, forKey: Self.voiceKey) } }
    @Published var speed: Double { didSet { UserDefaults.standard.set(speed, forKey: Self.speedKey) } }

    let voices: [VoiceInfo]
    let voiceGroups: [VoiceGroup]

    private let synth = AVSpeechSynthesizer()
    private var sentences: [String] = []
    private var currentUtterance: AVSpeechUtterance?
    private let logger = Logger(subsystem: "com.andrewweiland.readaloud", category: "speaker")
    private let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/ReadAloud.log")

    /// Transient message shown instead of "Idle" (e.g. "Nothing to read here"); cleared by load(text:).
    @Published var statusMessage: String?

    var status: String {
        if let m = statusMessage, !isSpeaking && !isPaused { return m }
        if sentenceCount == 0 || (!isSpeaking && !isPaused) { return "Idle" }
        return "\(isPaused ? "Paused" : "Speaking") \(currentIndex + 1)/\(sentenceCount)"
    }

    override init() {
        let all = AVSpeechSynthesisVoice.speechVoices().map { v in
            VoiceInfo(id: v.identifier, name: v.name, language: v.language,
                      quality: Self.qualityLabel(v.quality), qualityRank: v.quality.rawValue)
        }
        // English first, then by language code; within a language best quality first, then name.
        voices = all.sorted {
            let e0 = $0.language.hasPrefix("en"), e1 = $1.language.hasPrefix("en")
            if e0 != e1 { return e0 }
            if $0.language != $1.language { return $0.language < $1.language }
            if $0.qualityRank != $1.qualityRank { return $0.qualityRank > $1.qualityRank }
            return $0.name < $1.name
        }
        voiceGroups = Dictionary(grouping: voices, by: \.language).map { lang, vs in
            VoiceGroup(language: lang, title: Locale.current.localizedString(forIdentifier: lang) ?? lang, voices: vs)
        }.sorted {
            let e0 = $0.language.hasPrefix("en"), e1 = $1.language.hasPrefix("en")
            if e0 != e1 { return e0 }
            // en-US before other English
            if e0 && (($0.language == "en-US") != ($1.language == "en-US")) { return $0.language == "en-US" }
            return $0.language < $1.language
        }

        let saved = UserDefaults.standard.string(forKey: Self.voiceKey)
        // Best English: quality, then en-US, then a non-novelty (com.apple.voice.* / siri) id, then Samantha.
        func score(_ v: VoiceInfo) -> [Int] {
            [v.qualityRank, v.language == "en-US" ? 1 : 0,
             v.id.hasPrefix("com.apple.voice.") || v.id.contains("siri") ? 1 : 0, v.name == "Samantha" ? 1 : 0]
        }
        let best = all.filter { $0.language.hasPrefix("en") }
            .max { score($0).lexicographicallyPrecedes(score($1)) }
        voiceID = all.contains { $0.id == saved } ? saved! : (best?.id ?? all.first?.id ?? "")
        let s = UserDefaults.standard.double(forKey: Self.speedKey)
        speed = s == 0 ? 1.0 : min(2.5, max(0.5, s))

        super.init()
        synth.delegate = self
        let v = voices.first { $0.id == voiceID }
        log("launch: restored voice=\(v?.name ?? "none") [\(v?.quality ?? "-")] id=\(voiceID) speed=\(String(format: "%.2f", speed))x saved=\(saved != nil)")
    }

    private static func qualityLabel(_ q: AVSpeechSynthesisVoiceQuality) -> String {
        switch q {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return "Default"
        }
    }

    // MARK: Loading and transport

    func load(text: String) {
        stopCurrent()
        statusMessage = nil
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var out: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { out.append(s) }
            return true
        }
        sentences = out
        sentenceCount = out.count
        currentIndex = 0
        currentSentence = out.first ?? ""
        currentWordRange = nil
        isSpeaking = false
        isPaused = false
    }

    func play() {
        guard !sentences.isEmpty else { return }
        if isPaused {
            synth.continueSpeaking()
            isPaused = false
        } else if !isSpeaking {
            speak(at: currentIndex >= sentences.count ? 0 : currentIndex)
        }
    }

    func pause() {
        guard isSpeaking, !isPaused else { return }
        synth.pauseSpeaking(at: .immediate)
        isPaused = true
    }

    func togglePlayPause() { (isSpeaking && !isPaused) ? pause() : play() }

    func back() { guard !sentences.isEmpty else { return }; speak(at: max(0, currentIndex - 1)) }

    func forward() {
        guard !sentences.isEmpty, currentIndex + 1 < sentences.count else { return }
        speak(at: currentIndex + 1)
    }

    /// Jump by a number of sentences (clamped); used for the "previous paragraph" approximation.
    func skip(by n: Int) {
        guard !sentences.isEmpty else { return }
        speak(at: min(sentences.count - 1, max(0, currentIndex + n)))
    }

    func preview() {
        load(text: "Hello, this is a preview of the selected voice at the current speed.")
        play()
    }

    private func stopCurrent() {
        currentUtterance = nil   // delegate ignores callbacks for utterances that are no longer current
        synth.stopSpeaking(at: .immediate)
    }

    private func speak(at index: Int) {
        stopCurrent()
        guard index < sentences.count else { finish(); return }
        let text = sentences[index]
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(identifier: voiceID)
        u.rate = Self.rate(forSpeed: speed)
        currentUtterance = u
        currentIndex = index
        currentSentence = text
        currentWordRange = nil
        isSpeaking = true
        isPaused = false
        log("sentence \(index + 1)/\(sentences.count): \(text.prefix(60))")
        synth.speak(u)
    }

    private func finish() {
        isSpeaking = false
        isPaused = false
        currentWordRange = nil
        currentUtterance = nil
    }

    /// 1.0x = Default rate; above 1 scales linearly toward Max (reached at 2.5x), below 1 linearly toward the midpoint of Min and Default at 0.5x (Min itself is unusably slow).
    static func rate(forSpeed m: Double) -> Float {
        let d = Double(AVSpeechUtteranceDefaultSpeechRate), mx = Double(AVSpeechUtteranceMaximumSpeechRate)
        let mn = Double(AVSpeechUtteranceMinimumSpeechRate)
        let r = m >= 1 ? d + (mx - d) * (m - 1) / 1.5 : d - (d - (mn + d) / 2) * (1 - m) / 0.5
        return Float(min(mx, max(mn, r)))
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard utterance === self.currentUtterance else { return }
            self.currentWordRange = range
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard utterance === self.currentUtterance else { return }
            let next = self.currentIndex + 1
            if next < self.sentences.count { self.speak(at: next) } else { self.finish() }
        }
    }

    // MARK: Logging

    private func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}
