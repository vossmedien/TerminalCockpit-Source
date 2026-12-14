import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

enum SessionGoalAction: Equatable, Sendable {
    case inspect, formulate, pause, resume

    var title: String {
        switch self {
        case .inspect: String(localized: "Ziel prüfen", bundle: .main)
        case .formulate: String(localized: "Ziel formulieren", bundle: .main)
        case .pause: String(localized: "Ziel pausieren", bundle: .main)
        case .resume: String(localized: "Ziel fortsetzen", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .inspect: "target"
        case .formulate: "plus.circle"
        case .pause: "pause.circle"
        case .resume: "play.circle"
        }
    }
}

struct SessionGoalSnapshot {
    enum State: String {
        case absent, active, paused, usageLimited, blocked, budgetLimited, complete, unknown, pausePending

        var title: String {
            switch self {
            case .absent: String(localized: "Kein Ziel", bundle: .main)
            case .active: String(localized: "Ziel aktiv", bundle: .main)
            case .paused: String(localized: "Ziel pausiert", bundle: .main)
            case .usageLimited: String(localized: "Kontingentgrenze", bundle: .main)
            case .blocked: String(localized: "Ziel blockiert", bundle: .main)
            case .budgetLimited: String(localized: "Zielbudget erreicht", bundle: .main)
            case .complete: String(localized: "Ziel abgeschlossen", bundle: .main)
            case .unknown: String(localized: "Zielzustand nicht bestätigt", bundle: .main)
            case .pausePending: String(localized: "Zielpause nicht bestätigt", bundle: .main)
            }
        }

        /// The Signal role of the state: running is work, a limit or block needs the user, unconfirmed
        /// states ask for a check.
        var role: CockpitSignal.Role {
            switch self {
            case .absent, .paused: .muted
            case .active: .working
            case .usageLimited, .blocked: .error
            case .budgetLimited, .unknown, .pausePending: .review
            case .complete: .done
            }
        }

        func supports(_ requested: SessionGoalAction, isClaude: Bool) -> Bool {
            action == requested || (!isClaude && requested == .pause && self == .paused)
                || (!isClaude && requested == .resume && self == .active)
        }

        var action: SessionGoalAction {
            switch self {
            case .absent: .formulate
            case .active, .pausePending: .pause
            case .paused, .usageLimited: .resume
            case .blocked, .budgetLimited, .complete, .unknown: .inspect
            }
        }
    }

    let state: State
    let objective: String?
    var native: CodexThreadGoalSnapshot?

    func sameGoal(as other: Self) -> Bool {
        if let native, let expected = other.native {
            return native.createdAt == expected.createdAt && native.objective == expected.objective
                && native.tokenBudget == expected.tokenBudget
        }
        return objective == other.objective
    }
}

struct SessionGoalRequest: Identifiable {
    let id = UUID()
    let session: WorkspaceSession
    let action: SessionGoalAction
    let expected: SessionGoalSnapshot?
}

struct SessionGoalControl {
    let action: SessionGoalAction
    let enabled: Bool
    let perform: () -> Void
}

struct SessionGoalButton: View {
    let control: SessionGoalControl?
    let sessionID: SessionID

    var body: some View {
        if let control {
            Button(control.action.title, systemImage: control.action.symbol, action: control.perform)
                .buttonStyle(CockpitInlineButtonStyle())
                .disabled(!control.enabled)
                .help(control.action.title)
                .accessibilityIdentifier("session-goal-\(sessionID.rawValue.uuidString)")
        }
    }
}
