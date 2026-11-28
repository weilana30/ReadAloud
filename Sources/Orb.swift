import SwiftUI
import AppKit

func uiAnimation() -> Animation? {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeInOut(duration: 0.25)
}

/// Caption helper shared with the popover (spoken word in accent color, windowed around long sentences).
enum ControlBarView {
    static func attributedCaption(_ s: String, word: NSRange?, maxChars: Int = 44) -> AttributedString {
        let ns = s as NSString
        var text = s, w = word
        if ns.length > maxChars, let wr = word, wr.location + wr.length <= ns.length {
            var start = max(0, wr.location - 22)
            if start > 0 {   // begin at a word boundary
                let sp = ns.range(of: " ", range: NSRange(location: start, length: wr.location - start))
                if sp.location != NSNotFound { start = sp.location + 1 }
            }
            let end = min(ns.length, wr.location + wr.length + 14)
            let tail = end < ns.length ? "…" : ""
            text = (start > 0 ? "…" : "") + ns.substring(with: NSRange(location: start, length: end - start)) + tail
            w = NSRange(location: wr.location - start + (start > 0 ? 1 : 0), length: wr.length)
        }
        var a = AttributedString(text)
        if let w, let r = Range(w, in: text) {
            let n1 = text.distance(from: text.startIndex, to: r.lowerBound), n2 = text.distance(from: text.startIndex, to: r.upperBound)
            let lo = a.index(a.startIndex, offsetByCharacters: n1), hi = a.index(a.startIndex, offsetByCharacters: n2)
            a[lo..<hi].foregroundColor = .accentColor
            a[lo..<hi].font = .system(size: 12, weight: .semibold)
        }
        return a
    }
}

/// Hover state: `expanded` is driven by the controller (pointer tracking + 1.5 s collapse delay).
final class OrbModel: ObservableObject {
    @Published var expanded = false
    @Published var anchorTrailing = false      // orb sits at the right end of the panel; expands leftwards
}

/// 3–4 accent bars. Pulse while playing, flat when paused or Reduce Motion is on.
struct OrbWaveform: View {
    var playing: Bool
    private static let phases: [Double] = [0, 1.7, 3.1, 4.6]
    private static let rates: [Double] = [5.2, 6.6, 4.4, 7.4]

    var body: some View {
        let animate = playing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate {
            TimelineView(.animation) { ctx in bars(t: ctx.date.timeIntervalSinceReferenceDate) }
        } else {
            bars(t: nil)
        }
    }

    private func bars(t: Double?) -> some View {
        HStack(spacing: 2.5) {
            ForEach(0..<4, id: \.self) { i in
                let level = t.map { 0.5 + 0.5 * sin($0 * Self.rates[i] + Self.phases[i]) } ?? 0.15
                Capsule().fill(Color.accentColor)
                    .frame(width: 3, height: 4 + 10 * level)
            }
        }
        .frame(height: 16)
    }
}

struct OrbView: View {
    static let size: CGFloat = 30
    static let expandedWidth: CGFloat = 154
    static let margin: CGFloat = 10            // room for the soft shadow
    static var panelSize: NSSize { NSSize(width: expandedWidth + 2 * margin, height: size + 2 * margin) }

    @ObservedObject var speaker: Speaker
    @ObservedObject var model: OrbModel
    @ObservedObject var clickJump = ClickJump.shared
    var solidBackdrop = false                  // offscreen rendering cannot draw NSVisualEffectView
    private var playing: Bool { speaker.isSpeaking && !speaker.isPaused }

    var body: some View {
        ZStack(alignment: model.anchorTrailing ? .trailing : .leading) {
            Color.clear
            shape
        }
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
    }

    private var shape: some View {
        ZStack {
            if model.expanded {
                HStack(spacing: 0) {
                    Button { speaker.previousParagraph() } label: { Image(systemName: "backward.fill") }
                        .help("Previous paragraph")
                    Button { speaker.togglePlayPause() } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .help(playing ? "Pause" : "Play")
                    Button { speaker.nextParagraph() } label: { Image(systemName: "forward.fill") }
                        .help("Next paragraph")
                    Button { clickJump.mode.toggle() } label: {
                        Image(systemName: "cursorarrow.click")
                            .foregroundStyle(clickJump.mode ? Color.white : Color.primary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(clickJump.mode ? Color.accentColor : Color.clear))
                    }
                    .help("Click to jump")
                    .accessibilityLabel("Click to jump")
                    .accessibilityValue(clickJump.mode ? "On" : "Off")
                    Button { ControlBarController.shared.close() } label: { Image(systemName: "xmark") }
                        .help("Stop reading and reset")
                        .accessibilityLabel("Stop reading and reset")
                }
                .buttonStyle(BarButtonStyle())
                .transition(.opacity)
            } else {
                OrbWaveform(playing: playing).transition(.opacity)
            }
        }
        .frame(width: model.expanded ? Self.expandedWidth : Self.size, height: Self.size)
        .background { if solidBackdrop { Color(nsColor: .windowBackgroundColor) } else { BarVisualEffect() } }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
        .overlay(alignment: model.anchorTrailing ? .topLeading : .topTrailing) {   // click-to-jump indicator on the collapsed orb
            if clickJump.mode && !model.expanded {
                Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                    .offset(x: model.anchorTrailing ? -1 : 1, y: -1)
            }
        }
        .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
        .animation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                   ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.82), value: model.expanded)
        .animation(uiAnimation(), value: playing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Read Aloud controls")
    }
}
