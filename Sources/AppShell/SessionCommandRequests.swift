import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

struct PendingSessionOpen: Identifiable {
    enum Placement: Equatable { case currentTile, newTile }
    enum Conflict: Equatable {
        case currentProcessRunning
        case selectedThreadActive
        case bothProcessesRunning
    }

    let id = UUID()
    let current: WorkspaceSession
    let reference: ProjectSessionReference
    let placement: Placement
    let conflict: Conflict
}

struct PendingImportedSessionOpen: Identifiable {
    let id = UUID()
    let request: PendingSessionOpen
    let placement: PendingSessionOpen.Placement
    let interruptCurrent: Bool
    let interruptSelected: Bool
}

struct PendingSessionRename: Identifiable {
    let id = UUID()
    let reference: ProjectSessionReference
}

struct PendingSessionArchive: Identifiable {
    let id = UUID()
    let reference: ProjectSessionReference
    let stopsRunningTile: Bool
}

struct PendingSessionHandoff: Identifiable {
    let id = UUID()
    let current: WorkspaceSession
    /// The Codex thread being switched; `nil` when the tile runs Claude Code.
    let reference: ProjectSessionReference?
    let targetAccounts: [CodexAccountDescriptor]
    let sourceIsActive: Bool
    var claudeAccounts: [CodexAccountDescriptor] = []
    /// The Codex account whose thread a Claude tile came from.
    var originAccountID: AccountID?
    /// Codex accounts that run DeepSeek models; they are their own provider in the switch.
    var deepSeekAccountIDs: Set<AccountID> = []
}

enum SessionCommandUIError: LocalizedError {
    case runtimeUnavailable
    case workingDirectoryUnavailable
    case sessionOwnedByAnotherWindow
    case persistenceUnavailable

    var errorDescription: String? {
        switch self {
        case .runtimeUnavailable: String(
                localized: "Für die neue Kachel konnte kein Terminal erzeugt werden.",
                bundle: .main,
            )
        case .workingDirectoryUnavailable: String(localized: "Der Projektordner ist nicht erreichbar.", bundle: .main)
        case .sessionOwnedByAnotherWindow: String(
                localized: "Die Session wird bereits sicher in einem anderen Fenster verwaltet.",
                bundle: .main,
            )
        case .persistenceUnavailable: String(
                localized: "Der neue Kachelzustand konnte nicht sicher gespeichert werden.",
                bundle: .main,
            )
        }
    }
}
