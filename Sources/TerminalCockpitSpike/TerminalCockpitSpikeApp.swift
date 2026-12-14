import SwiftUI

@main
struct TerminalCockpitSpikeApp: App {
    @StateObject private var model = SpikeViewModel.live()

    var body: some Scene {
        WindowGroup("Terminal Cockpit · PTY Spike") {
            SpikeContentView(model: model)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
    }
}
