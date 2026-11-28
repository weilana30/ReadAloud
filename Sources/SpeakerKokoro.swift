import AVFoundation

extension Speaker {
    /// Shared by the Kokoro and MLX players: a sentence's audio has begun.
    func kokoroSentence(_ idx: Int) {
        guard kokoroActive || mlxActive, idx < sentences.count else { return }
        currentIndex = idx
        currentSentence = sentences[idx]
        currentWordRange = nil
        if paragraphs[idx] != paraStart.para { paraStart = (paragraphs[idx], Date()) }
        log("sentence \(idx + 1)/\(sentences.count): \(sentences[idx].prefix(60))")
        onSentenceStart?(idx, sentences[idx])
    }

    #if KOKORO
    /// Kokoro path of speak(at:): same state changes, but the sentence-start event fires when its audio actually begins.
    func speakKokoro(at index: Int, sid: Int) {
        if index == 0 || paragraphs[index - 1] != paragraphs[index] { paraStart = (paragraphs[index], Date()) }
        else if paragraphs[index] != paraStart.para { paraStart = (paragraphs[index], .distantPast) }
        kokoroActive = true
        currentIndex = index
        endedAtEnd = false
        currentSentence = sentences[index]
        currentWordRange = nil
        isSpeaking = true
        isPaused = false
        log("kokoro: start at sentence \(index + 1)/\(sentences.count) sid=\(sid)")
        kokoro.start(at: index, sid: sid, rate: speed)
    }

    /// Look-ahead for the next page (AX text before scrolling, top-band OCR): pre-synthesizes its first sentences. Kokoro only.
    func speculate(_ items: [String], urgent: Bool) {
        guard KokoroEngine.isAvailable, let sid = KokoroEngine.sid(of: voiceID) else { return }
        kokoro.speculate(items, sid: sid, urgent: urgent)
    }

    /// A page turn is starting: drop queued look-ahead work and keep the model warm.
    func prepareForTurn() { if kokoroActive { kokoro.prepareForTurn() } }

    /// Loads the Kokoro model in the background when the Kokoro voice is selected.
    func warmUp() { mlxWarmUp(); if KokoroEngine.isAvailable, KokoroEngine.sid(of: voiceID) != nil { KokoroEngine.shared.preload() } }

    #else
    func speculate(_ items: [String], urgent: Bool) {}
    func prepareForTurn() {}
    func warmUp() { mlxWarmUp() }
    #endif

    func log(_ message: String) {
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
