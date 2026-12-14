import SwiftUI

enum WorkspaceMode: Hashable { case grid, jev, orchestration }

/// The same destinations as the sidebar, as one "Raster ▾" pop-up in the sessions header beside
/// "Anordnen" (board docs/design/2026-11-20-signal-alle-bereiche, artboard `Main`); the native menu
/// picker stays, as the board keeps native pickers.
struct WorkspaceModePicker: View {
    @Binding var mode: WorkspaceMode
    let orchestrationAvailable: Bool

    var body: some View {
        Picker(String(localized: "Ansicht", bundle: .main), selection: $mode) {
            Label(String(localized: "Raster", bundle: .main), systemImage: "square.grid.2x2")
                .tag(WorkspaceMode.grid)
            Label(String(localized: "Jev & Agenten", bundle: .main), systemImage: "brain.head.profile")
                .tag(WorkspaceMode.jev)
            Label(
                String(localized: "Orchestrierung", bundle: .main),
                systemImage: "point.3.connected.trianglepath.dotted",
            )
            .tag(WorkspaceMode.orchestration).disabled(!orchestrationAvailable)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .help(String(localized: "Ansicht wählen: Raster, Jev & Agenten oder Orchestrierung", bundle: .main))
        .accessibilityLabel(String(localized: "Ansicht", bundle: .main))
    }
}
