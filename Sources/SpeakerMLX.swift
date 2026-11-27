import AVFoundation

extension Speaker {
    /// Apple voice for the AVSpeech path: the selected one, or (Kokoro/MLX voice selected but unavailable or failed) the fallback (Ava).
    var appleVoiceID: String {
        voiceID.hasPrefix("kokoro:") || voiceID.hasPrefix("mlx:") ? (Self.fallbackAppleVoice()?.id ?? voiceID) : voiceID
    }

    func fallbackNotice(_ e: MLXEngine) -> String {
        "\(Self.engineLabel(e)) voice unavailable \u{2014} using \(Self.fallbackAppleVoice().map(VoiceCuration.baseName) ?? "Ava")"
    }

    func makeMLXPlayer() -> MLXPlayer {
        let m = MLXPlayer()
        m.count = { [unowned self] in self.sentences.count }
        m.text = { [unowned self] in self.sentences[$0] }
        m.paragraph = { [unowned self] in self.paragraphs[$0] }
        m.onSentence = { [unowned self] in self.kokoroSentence($0) }
        m.onWord = { [unowned self] i, r in
            guard i == self.currentIndex else { return }
            self.currentWordRange = r; self.onWord?(r); self.onWordAt?(i, r)
            if self.pendingStop != nil { self.firePendingStop() }
        }
        m.onFinished = { [unowned self] in self.finish(); self.endedAtEnd = true; self.onQueueEnd?() }
        m.onPreparing = { [unowned self] on in self.setPreparing(on) }
        m.onEngineReset = { [unowned self] in if self.mlxActive && self.isSpeaking && !self.isPaused { self.speak(at: self.currentIndex) } }
        m.onFailure = { [unowned self] e, msg in self.mlxFailure(e, msg) }
        MLXManager.shared.onPreparing = { [unowned self] on in self.setPreparing(on) }
        MLXManager.shared.onFailure = { [unowned self] e, msg in self.mlxFailure(e, msg) }
        return m
    }

    private func setPreparing(_ on: Bool) {
        if on { if notice == nil { notice = "Preparing voice\u{2026}" } }
        else if notice == "Preparing voice\u{2026}" { notice = nil }
    }

    func speakMLX(at index: Int, engine: MLXEngine, voice: String) {
        if index == 0 || paragraphs[index - 1] != paragraphs[index] { paraStart = (paragraphs[index], Date()) }
        else if paragraphs[index] != paraStart.para { paraStart = (paragraphs[index], .distantPast) }
        mlxActive = true
        currentIndex = index
        endedAtEnd = false
        currentSentence = sentences[index]
        currentWordRange = nil
        isSpeaking = true
        isPaused = false
        log("mlx: start at sentence \(index + 1)/\(sentences.count) \(engine.rawValue)/\(voice)")
        mlx.start(at: index, engine: engine, voice: voice, rate: speed)
    }

    /// The helper or an engine failed to start/load/stay up: use the Apple fallback voice for the rest of the session.
    func mlxFailure(_ e: MLXEngine, _ message: String) {
        guard !mlxFailed else { return }
        mlxFailed = true
        let wasReading = mlxActive && isSpeaking && !isPaused
        log("mlx: falling back to \(Self.fallbackAppleVoice()?.name ?? "Apple voice") for this session: \(message)")
        mlx.stop(); mlxActive = false
        if wasReading { speak(at: currentIndex) }
        notice = fallbackNotice(e)
    }

    /// Starts loading the selected MLX engine in the background (Start reading clicked / reading started).
    func mlxWarmUp() {
        guard !mlxFailed, let m = Self.mlxVoice(of: voiceID) else { return }
        _ = mlx
        MLXManager.shared.preload(m.engine)
    }
}
