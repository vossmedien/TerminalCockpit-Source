import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// The one vocabulary for session status: the same word, colour and symbol everywhere, in the Signal
/// colours (amber works, coral waits for you, mint is done). Red is reserved for failures; sky marks
/// work that runs behind an idle main agent.
extension SessionStatus {
    var title: String {
        switch self {
        case .working: String(localized: "Arbeitet", bundle: .main)
        case let .subagents(count): String(localized: "Subagenten arbeiten (\(count))", bundle: .main)
        case .checking: String(localized: "Status wird ermittelt", bundle: .main)
        case .unavailable: String(localized: "Keine Rückmeldung", bundle: .main)
        case let .background(count): String(localized: "Hintergrund läuft (\(count))", bundle: .main)
        case .waiting: String(localized: "Wartet auf dich", bundle: .main)
        case .limited: String(localized: "Limit erreicht", bundle: .main)
        case .blocked: String(localized: "Goal blockiert", bundle: .main)
        case .outOfCredit: String(localized: "Guthaben leer", bundle: .main)
        case .paused: String(localized: "Goal pausiert", bundle: .main)
        case .ready: String(localized: "Bereit", bundle: .main)
        case .done: String(localized: "Fertig", bundle: .main)
        case .stopped: String(localized: "Nicht verbunden", bundle: .main)
        case .scopeStopped(.user): String(localized: "Manuell gestoppt", bundle: .main)
        case .scopeStopped(.control): String(localized: "Durch Steuerung gestoppt", bundle: .main)
        case .scopeStopped(.inactivity): String(localized: "Inaktivitätsstopp", bundle: .main)
        case .scopeStopped(nil): String(localized: "Gestoppt · Grund unbekannt", bundle: .main)
        case .sleeping: String(localized: "Schläft", bundle: .main)
        case .resourceWaiting: String(localized: "Wartet auf Ressourcen", bundle: .main)
        case .resourceUnknown: String(localized: "Ressourcenzustand ungeklärt", bundle: .main)
        case .failed: String(localized: "Fehler", bundle: .main)
        }
    }

    /// One word without the count, for narrow places that show the count beside it.
    var shortTitle: String {
        switch self {
        case .subagents: String(localized: "Subagenten", bundle: .main)
        case .background: String(localized: "Hintergrund", bundle: .main)
        default: title
        }
    }

    var color: Color {
        switch self {
        case .working: CockpitSignal.workingText
        case .subagents, .background: CockpitSignal.info
        case .waiting: CockpitSignal.actionText
        case .ready, .stopped, .scopeStopped, .sleeping, .resourceWaiting, .resourceUnknown,
             .checking, .unavailable, .limited, .blocked, .paused: CockpitSignal.secondary
        case .done: CockpitSignal.doneText
        case .failed, .outOfCredit: CockpitSignal.actionText
        }
    }

    /// A system symbol for places that cannot draw the ring, e.g. menus.
    var symbol: String {
        switch self {
        case .working: "circle.dotted.circle"
        case .subagents: "circle.lefthalf.filled"
        case .background: "circle.dashed"
        case .checking: "circle.dotted"
        case .unavailable: "bolt.slash.circle"
        case .waiting: "hand.raised.circle.fill"
        case .limited: "hourglass"
        case .blocked: "pause.circle"
        case .outOfCredit: "creditcard.trianglebadge.exclamationmark"
        case .paused: "pause.circle.fill"
        case .ready: "circle"
        case .done: "checkmark.circle.fill"
        case .stopped: "stop.circle"
        case .scopeStopped: "lock.circle"
        case .sleeping: "moon.zzz"
        case .resourceWaiting: "hourglass"
        case .resourceUnknown: "questionmark.circle"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    /// Sort order for lists: what needs the user first, then running work, then rest.
    var urgency: Int {
        switch self {
        case .failed, .outOfCredit: 0
        case .waiting: 1
        case .working: 2
        case .subagents: 3
        case .background: 4
        case .limited: 5
        case .blocked, .paused: 5
        case .done: 6
        case .checking, .unavailable: 7
        case .ready: 8
        case .stopped, .scopeStopped, .sleeping: 9
        case .resourceWaiting, .resourceUnknown: 7
        }
    }
}

/// Hands every view the same status for a session, wherever it is drawn. With `rows`, a reader
/// depends only on its own session's row (TC#79); the value stays equal while the rows change.
struct SessionStatusProvider: Equatable {
    let statuses: [SessionID: SessionStatus]
    var rows: CockpitSessionRowLookup?

    init(statuses: [SessionID: SessionStatus]) {
        self.statuses = statuses
    }

    init(rows: CockpitSessionRowLookup) {
        statuses = [:]
        self.rows = rows
    }

    @MainActor
    func callAsFunction(_ id: SessionID) -> SessionStatus? {
        rows.map { $0.status(id) } ?? statuses[id]
    }
}

extension EnvironmentValues {
    @Entry var sessionStatusProvider: SessionStatusProvider?
}
