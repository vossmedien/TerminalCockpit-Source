import DesignSystem
import Foundation
import SwiftUI

struct TerminalSurfacePlaceholder: View {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let isInViewport: Bool

    var body: some View {
        // Signal's empty state on the Signal ground: a black terminal field stayed black in light mode.
        CockpitSignalEmptyState(title, systemImage: symbol, message: message)
            .background(CockpitSignal.ink)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(message)
    }

    private var title: String {
        if scopeStopped {
            return String(localized: "Bereich gestoppt", bundle: .main)
        }
        if let state = resourceState {
            return state.title
        }
        if awaitingRestore {
            return isRestoring ? String(localized: "Session wird wiederhergestellt", bundle: .main)
                : String(localized: "Nicht gestartet", bundle: .main)
        }
        if runtime == nil {
            return String(localized: "Terminal nicht verfügbar", bundle: .main)
        }
        if !isInViewport {
            return String(localized: "Live-Renderer pausiert", bundle: .main)
        }
        return String(localized: "Terminal wird verbunden", bundle: .main)
    }

    private var message: String {
        if scopeStopped {
            return String(
                localized: "Gestoppt und gesperrt, bis du „Fortsetzen“ wählst. Nichts startet automatisch.",
                bundle: .main,
            )
        }
        if let state = resourceState {
            return state.detail + " · " + String(localized: "Gezielt über Ressourcen fortsetzen.", bundle: .main)
        }
        if awaitingRestore, !isRestoring {
            return String(localized: "Startet erst, wenn du sie über „…“ › Prozess startest.", bundle: .main)
        }
        if awaitingRestore {
            return String(
                localized: """
                Die Session wartet auf die bestätigte Wiederherstellung \
                und startet nicht still im Hintergrund.
                """,
                bundle: .main,
            )
        }
        if runtime == nil {
            return String(
                localized: "Für \(session.session) konnte kein Terminal erzeugt werden.",
                bundle: .main,
            )
        }
        if !isInViewport {
            return String(localized: "Der Prozess läuft im Hintergrund weiter.", bundle: .main)
        }
        return String(localized: "Die interaktive Oberfläche wird vorbereitet.", bundle: .main)
    }

    private var symbol: String {
        if scopeStopped {
            return "lock.fill"
        }
        if let state = resourceState {
            return state.symbol
        }
        if awaitingRestore {
            return isRestoring ? "arrow.clockwise" : "pause.circle"
        }
        if runtime == nil {
            return "exclamationmark.triangle.fill"
        }
        return isInViewport ? "terminal" : "pause.rectangle"
    }

    private var scopeStopped: Bool {
        CockpitGlobalStopPolicy.shared.isStopped || CockpitScopeStopLatch.shared.blocks(
            session: session.id,
            project: session.projectID,
        )
    }

    private var resourceState: CockpitResourceState? {
        CockpitResourceComposition.shared.state(for: session.id)
    }

    private var isRestoring: Bool {
        CockpitRestoreInFlight.showsProgress(for: session.id)
    }

    private var awaitingRestore: Bool {
        if case .pending = session.restoration {
            return true
        }
        return runtime?.requiresRestore == true
    }
}
