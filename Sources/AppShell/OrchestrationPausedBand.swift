import DesignSystem
import SwiftUI

/// Says on the Agents page why nothing moves while the orchestrator is paused; the action to continue
/// stays the header's "Fortsetzen", so the band carries none.
struct OrchestrationPausedBand: View {
    private static var message: String {
        String(
            localized: "Pausiert. Der Orchestrator bewertet und startet nichts; der Chat bleibt verfügbar.",
            bundle: .main,
        )
    }

    var body: some View {
        // One line in the band; the whole sentence stays in the help tag where it is cut.
        CockpitSignalBand(role: .info, title: Self.message) {
            EmptyView()
        }
        .help(Self.message)
    }
}
