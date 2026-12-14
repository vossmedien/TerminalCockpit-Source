import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// Ending, restarting and closing a session, the same in the tile menu and the detail view.
struct SessionProcessActions: View {
    let session: WorkspaceSession
    let actions: ProjectSessionActions
    var afterAction: () -> Void = {}
    @Environment(\.sessionRuntimeRunning) private var isRunning

    var body: some View {
        if isRunning {
            if let refresh = actions.refreshTerminal {
                row(String(localized: "Terminal neu zeichnen", bundle: .main), "arrow.clockwise", refresh)
                    .help(String(
                        localized: "Aktualisiert die Darstellung; Prozess, Thread und Ziel laufen weiter.",
                        bundle: .main,
                    ))
            }
            row(String(localized: "Prozess beenden", bundle: .main), "stop.circle", actions.stop)
        } else {
            row(String(localized: "Prozess neu starten", bundle: .main), "arrow.clockwise", actions.retryLocalProcess)
        }
        row(String(localized: "Beenden und schließen", bundle: .main), "xmark.rectangle", actions.closeTile)
    }

    private func row(_ title: String, _ systemImage: String, _ action: @escaping () -> Void) -> some View {
        Button {
            afterAction()
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
                .padding(.horizontal, CockpitSpacing.small)
        }
        .buttonStyle(CockpitRowButtonStyle())
    }
}

extension EnvironmentValues {
    /// Whether the session's local process runs; views without a runtime assume it does.
    @Entry var sessionRuntimeRunning: Bool = true
}
