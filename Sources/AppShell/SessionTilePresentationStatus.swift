import CockpitInboxFeature
import DesignSystem
import Foundation
import SessionFeature
import SwiftUI
import UsageFeature

struct SessionTilePresentationStatus: Equatable {
    enum Action: Equatable {
        case authenticate
        case repairRestore
        case reviewTrust
        case resumeGoal
        case trustClaudeFolder
        case retryLocalProcess
        case reconnect
        case closeTile
    }

    let title: String
    let systemImage: String
    let color: Color
    let action: Action?
    let detail: String?
    /// Nothing is wrong: the session's shared status says more than a connection state.
    var isOperational = false

    static func resolve(
        activity: WorkspaceSession.Activity,
        isProcessRunning: Bool,
        isRendererActive: Bool,
        restoration: WorkspaceSession.Restoration = .none,
        usageState: AccountUsageState? = nil,
        lifecycleState: TerminalLifecycleState? = nil,
        canRestart: Bool = false,
        terminalSnapshot: String = "",
        workingDirectory: String = "",
        catalogReference: ProjectSessionReference? = nil,
        scopeStopped: Bool = false,
        isRestoring: Bool = true,
        missingWorktree: MissingWorktree? = nil,
    ) -> Self {
        if scopeStopped {
            return .scopeStopped
        }
        // A gone worktree that Git does not prove integrated is neither a failure nor finished: the
        // tile names the branch, the commit and the way back (`CockpitRemovedWorktrees.missing`).
        if let missingWorktree, !missingWorktree.isIntegrated {
            return missingWorktree
                .hasNoOwnWork ? .worktreeWithoutOwnWork(missingWorktree) : .worktreeMissing(missingWorktree)
        }
        if let status = restorationStatus(restoration, usageState: usageState, isRestoring: isRestoring) {
            return status
        }
        if let status = trustStatus(snapshot: terminalSnapshot, workingDirectory: workingDirectory) {
            return status
        }
        if let status = goalResumeStatus(snapshot: terminalSnapshot) {
            return status
        }
        if let status = claudeTrustStatus(snapshot: terminalSnapshot) ?? claudeSetupStatus(snapshot: terminalSnapshot) {
            return status
        }
        if let status = lifecycleStatus(
            lifecycleState,
            canRestart: canRestart,
            isProcessRunning: isProcessRunning,
        ) {
            return status
        }
        if let status = catalogStatus(catalogReference) {
            return status
        }
        return operationalStatus(
            activity: activity,
            isProcessRunning: isProcessRunning,
            isRendererActive: isRendererActive,
        )
    }
}

private extension SessionTilePresentationStatus {
    static func restorationStatus(
        _ restoration: WorkspaceSession.Restoration,
        usageState: AccountUsageState?,
        isRestoring: Bool,
    ) -> Self? {
        if case let .failed(failure) = restoration {
            if failure.workingDirectoryRemoved {
                return .workingDirectoryRemoved
            }
            return Self(
                title: String(localized: "Wiederherstellung fehlgeschlagen", bundle: .main),
                systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
                color: CockpitSignal.actionText,
                action: restorationAction(for: failure.recovery),
                detail: failure.message,
            )
        }
        if case let .authRequired(message) = usageState {
            return Self(
                title: String(localized: "Anmeldung erforderlich", bundle: .main),
                systemImage: "person.badge.key.fill",
                color: CockpitSignal.workingText,
                action: .authenticate,
                detail: message,
            )
        }
        if case .pending = restoration {
            guard isRestoring else { return .awaitingStart }
            return Self(
                title: String(localized: "Wird wiederhergestellt", bundle: .main),
                systemImage: "arrow.trianglehead.2.clockwise.rotate.90.circle.fill",
                color: CockpitSignal.info,
                action: nil,
                detail: String(
                    localized: """
                    Die Session wartet auf die bestätigte Wiederherstellung \
                    und startet nicht still im Hintergrund.
                    """,
                    bundle: .main,
                ),
            )
        }
        return nil
    }

    static func trustStatus(snapshot: String, workingDirectory: String) -> Self? {
        if SessionTerminalAttentionClassifier.isTrustPrompt(
            snapshot,
            expectedWorkingDirectory: workingDirectory,
        ) {
            return Self(
                title: String(localized: "Vertrauen bestätigen", bundle: .main),
                systemImage: "checkmark.shield.fill",
                color: CockpitSignal.workingText,
                action: .reviewTrust,
                detail: String(
                    localized: "Codex zeigt im Terminal eine Vertrauensabfrage für diesen Projektordner.",
                    bundle: .main,
                ),
            )
        }
        return nil
    }

    static func lifecycleStatus(
        _ lifecycleState: TerminalLifecycleState?,
        canRestart: Bool,
        isProcessRunning: Bool,
    ) -> Self? {
        if case let .failed(failure) = lifecycleState {
            return Self(
                title: String(localized: "Terminalfehler", bundle: .main),
                systemImage: "exclamationmark.octagon.fill",
                color: CockpitSignal.actionText,
                action: canRestart && !isProcessRunning ? .retryLocalProcess : nil,
                detail: failure.message,
            )
        }
        if case .exited(_, requested: true) = lifecycleState {
            return Self(
                title: String(localized: "Lokal beendet", bundle: .main),
                systemImage: "stop.circle.fill",
                color: CockpitSignal.secondary,
                action: canRestart && !isProcessRunning ? .retryLocalProcess : nil,
                detail: String(localized: "Der lokale Prozess wurde bewusst beendet.", bundle: .main),
            )
        }
        if case let .exited(code?, requested: false) = lifecycleState, code != 0 {
            return Self(
                title: String(localized: "Prozess mit Fehler beendet", bundle: .main),
                systemImage: "exclamationmark.circle.fill",
                color: CockpitSignal.actionText,
                action: canRestart && !isProcessRunning ? .retryLocalProcess : nil,
                detail: String(
                    localized: "Der lokale Prozess endete mit Exit-Code \(code).",
                    bundle: .main,
                ),
            )
        }
        return nil
    }

    static func catalogStatus(_ reference: ProjectSessionReference?) -> Self? {
        if reference?.reachability == .workingDirectoryUnavailable {
            return Self(
                title: String(localized: "Projektordner nicht erreichbar", bundle: .main),
                systemImage: "folder.badge.questionmark",
                color: CockpitSignal.workingText,
                action: .repairRestore,
                detail: reference?.workingDirectory,
            )
        }
        if reference?.reachability == .accountUnavailable {
            return Self(
                title: String(localized: "Account nicht erreichbar", bundle: .main),
                systemImage: "network.slash",
                color: CockpitSignal.workingText,
                action: .reconnect,
                detail: String(
                    localized: """
                    Der Sessionkatalog dieses Accounts konnte nicht erreicht werden. \
                    Die lokale TUI kann weiterlaufen.
                    """,
                    bundle: .main,
                ),
            )
        }
        if reference?.status == .systemError {
            return Self(
                title: String(localized: "Codex meldet einen Systemfehler", bundle: .main),
                systemImage: "exclamationmark.icloud.fill",
                color: CockpitSignal.actionText,
                action: .reconnect,
                detail: String(
                    localized: "Der Sessionkatalog meldet für diesen Thread einen Systemfehler.",
                    bundle: .main,
                ),
            )
        }
        return nil
    }

    static func operationalStatus(
        activity: WorkspaceSession.Activity,
        isProcessRunning: Bool,
        isRendererActive: Bool,
    ) -> Self {
        if isRendererActive {
            return Self(
                title: activity == .waiting
                    ? String(localized: "Wartet · live", bundle: .main)
                    : String(localized: "Terminal live", bundle: .main),
                systemImage: activity == .waiting ? activity.symbol : "rectangle.inset.filled.and.person.filled",
                color: activity == .waiting ? activity.color : CockpitSignal.doneText,
                action: nil,
                detail: nil,
                isOperational: true,
            )
        }
        if isProcessRunning {
            return Self(
                title: String(localized: "Läuft im Hintergrund", bundle: .main),
                systemImage: "rectangle.stack.badge.play.fill",
                color: CockpitSignal.secondary,
                action: nil,
                detail: nil,
                isOperational: true,
            )
        }
        return Self(
            title: activity.title,
            systemImage: activity.symbol,
            color: activity.color,
            action: nil,
            detail: nil,
            isOperational: true,
        )
    }
}
