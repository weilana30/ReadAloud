import SwiftUI
import AppKit

struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { BarButtonBody(configuration: configuration) }
    struct BarButtonBody: View {
        let configuration: ButtonStyle.Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.2 : hovering ? 0.12 : 0)))
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}

struct BarVisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Control-bar toggle for "Turn pages automatically" (shown only for book-like targets).
struct PageTurnToggle: View {
    @ObservedObject var reader: Reader
    var body: some View {
        Button { reader.autoTurnPages.toggle() } label: {
            Image(systemName: "book.pages")
                .symbolVariant(reader.autoTurnPages ? .fill : .none)
                .foregroundStyle(reader.autoTurnPages ? Color.accentColor : Color.secondary)
        }
        .help("Turn pages automatically")
        .accessibilityLabel("Turn pages automatically")
        .accessibilityValue(reader.autoTurnPages ? "On" : "Off")
    }
}
