import SwiftUI
import AppKit

private let sampleText = """
Welcome to Read Aloud. This is a short paragraph used to test sentence by sentence playback. \
Each sentence is queued as its own utterance, so skipping back and forward is easy. \
You can change the voice or the speed while it is reading. \
The new settings take effect from the next sentence. \
Premium voices sound the most natural, if you have downloaded them. \
That is the end of the sample.
"""

@main
struct ReadAloudApp: App {
    @StateObject private var speaker: Speaker

    init() {
        let s = Speaker()
        _speaker = StateObject(wrappedValue: s)
        if CommandLine.arguments.contains("--debug-speak") {
            DispatchQueue.main.async { s.load(text: sampleText); s.play() }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(speaker: speaker)
        } label: {
            Image(systemName: "waveform")
        }
        .menuBarExtraStyle(.window)
    }
}

struct PopoverView: View {
    @ObservedObject var speaker: Speaker

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Read Aloud").font(.headline)
            Text(speaker.status).font(.subheadline).foregroundStyle(.secondary)

            Picker("Voice", selection: $speaker.voiceID) {
                ForEach(speaker.voiceGroups) { group in
                    Section(group.title) {
                        ForEach(group.voices) { v in
                            Text("\(v.name) (\(v.quality))").tag(v.id)
                        }
                    }
                }
            }

            HStack {
                Text("Speed")
                Slider(value: $speaker.speed, in: 0.5...2.5, step: 0.05)
                Text(String(format: "%.1f×", speaker.speed)).monospacedDigit().frame(width: 40, alignment: .trailing)
            }

            HStack(spacing: 16) {
                Spacer()
                Button { speaker.back() } label: { Image(systemName: "backward.fill") }
                Button { speaker.togglePlayPause() } label: {
                    Image(systemName: speaker.isSpeaking && !speaker.isPaused ? "pause.fill" : "play.fill")
                }
                Button { speaker.forward() } label: { Image(systemName: "forward.fill") }
                Spacer()
            }
            .buttonStyle(.borderless)
            .imageScale(.large)

            HStack {
                Button("Preview voice") { speaker.preview() }
                Button("Debug: read sample") { speaker.load(text: sampleText); speaker.play() }
            }
            .controlSize(.small)

            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        .padding(12)
        .frame(width: 300)
    }
}
