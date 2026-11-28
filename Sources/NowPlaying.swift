import AppKit
import Combine
import MediaPlayer

/// Publishes reading state to Control Center's Now Playing and routes headphone/media-key remote commands to the Speaker.
final class NowPlaying {
    static let shared = NowPlaying()
    private weak var speaker: Speaker?
    private var bag = Set<AnyCancellable>()
    private var pending = false
    private var iconCache: [String: NSImage] = [:]
    private var lastLog = ""

    func attach(speaker s: Speaker) {
        speaker = s
        registerCommands()
        s.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &bag)
        scheduleUpdate()
    }

    // MARK: Remote commands (headphones, F8, Control Center)

    func play() { appLog("remote: play"); speaker?.play() }
    func pause() { appLog("remote: pause"); speaker?.pause() }
    func toggle() { appLog("remote: togglePlayPause"); speaker?.togglePlayPause() }
    func next() { appLog("remote: next paragraph"); speaker?.nextParagraph() }
    func previous() { appLog("remote: previous paragraph"); speaker?.previousParagraph() }
    func skipForward() { appLog("remote: skipForward (next sentence)"); speaker?.forward() }
    func skipBackward() { appLog("remote: skipBackward (previous sentence)"); speaker?.back() }

    private func registerCommands() {
        let c = MPRemoteCommandCenter.shared()
        func bind(_ cmd: MPRemoteCommand, _ f: @escaping () -> Void) {
            cmd.isEnabled = true
            cmd.addTarget { [weak self] _ in
                guard let s = self?.speaker, !s.sentences.isEmpty else { return .noActionableNowPlayingItem }
                DispatchQueue.main.async { f() }
                return .success
            }
        }
        bind(c.playCommand) { [unowned self] in play() }
        bind(c.pauseCommand) { [unowned self] in pause() }
        bind(c.togglePlayPauseCommand) { [unowned self] in toggle() }
        bind(c.nextTrackCommand) { [unowned self] in next() }
        bind(c.previousTrackCommand) { [unowned self] in previous() }
        for cmd in [c.skipForwardCommand, c.skipBackwardCommand] { cmd.preferredIntervals = [10] }
        bind(c.skipForwardCommand) { [unowned self] in skipForward() }
        bind(c.skipBackwardCommand) { [unowned self] in skipBackward() }
        for cmd in [c.stopCommand, c.seekForwardCommand, c.seekBackwardCommand, c.changePlaybackPositionCommand, c.changePlaybackRateCommand,
                    c.changeRepeatModeCommand, c.changeShuffleModeCommand, c.likeCommand, c.dislikeCommand, c.bookmarkCommand,
                    c.ratingCommand, c.enableLanguageOptionCommand, c.disableLanguageOptionCommand] as [MPRemoteCommand] {
            cmd.isEnabled = false
        }
    }

    /// Debug (--debug-remote): invokes the registered handlers in-process via the same closures the system would call.
    func debugRun() {
        let steps: [(Double, String, () -> Void)] = [
            (3, "pause", { self.pause() }), (5, "play", { self.play() }), (7, "toggle", { self.toggle() }),
            (9, "toggle", { self.toggle() }), (11, "next", { self.next() }), (13, "previous", { self.previous() })]
        for (t, _, f) in steps { DispatchQueue.main.asyncAfter(deadline: .now() + t) { f() } }
    }

    // MARK: Now Playing info

    private func scheduleUpdate() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in self?.pending = false; self?.update() }
    }

    private func update() {
        guard let s = speaker else { return }
        let center = MPNowPlayingInfoCenter.default()
        guard !s.sentences.isEmpty, s.isSpeaking || s.isPaused else {
            if center.playbackState != .stopped { appLog("nowplaying: cleared") }
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            lastLog = ""
            return
        }
        let t = Reader.shared.target
        let app = t?.appName ?? Reader.shared.readingApp ?? "Read Aloud"
        var title = t?.title ?? ""
        if title.isEmpty { title = app }
        var sentence = s.currentSentence.trimmingCharacters(in: .whitespacesAndNewlines)
        if sentence.count > 90 { sentence = String(sentence.prefix(90)) + "\u{2026}" }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: app,
            MPMediaItemPropertyAlbumTitle: sentence,
            MPMediaItemPropertyPlaybackDuration: Double(max(1, s.sentenceCount)),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(min(s.currentIndex, s.sentenceCount)),
            MPNowPlayingInfoPropertyPlaybackRate: s.isPaused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let img = icon(for: t) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        center.nowPlayingInfo = info
        center.playbackState = s.isPaused ? .paused : .playing
        let line = "\(s.isPaused ? "paused" : "playing") | \(title) | \(app) | \(sentence.prefix(40))"
        if line != lastLog { lastLog = line; appLog("nowplaying: " + line) }
    }

    private func icon(for t: ReadTarget?) -> NSImage? {
        guard let t else { return NSApp?.applicationIconImage }
        let key = t.bundleID ?? t.appName
        if let i = iconCache[key] { return i }
        let img = NSRunningApplication(processIdentifier: t.pid)?.icon ?? NSApp?.applicationIconImage
        if let img { iconCache[key] = img }
        return img
    }
}
