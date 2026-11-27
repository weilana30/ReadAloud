import SwiftUI
import AppKit

final class AppState: ObservableObject {
    @Published var status = "Idle"
}

@main
struct ReadAloudApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            VStack(alignment: .leading, spacing: 8) {
                Text("Read Aloud").font(.headline)
                Text(state.status).font(.subheadline).foregroundStyle(.secondary)
                Divider()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .padding(12)
            .frame(width: 220)
        } label: {
            Image(systemName: "waveform")
        }
        .menuBarExtraStyle(.window)
    }
}
