import PersistenceAPI
import SessionFeature

enum ProjectSessionUnarchiveState: Equatable {
    case idle
    case running
    case awaitingCatalogConfirmation
}

struct ProjectSessionUnarchiveAndOpenRequest {
    let reference: ProjectSessionReference
    let dismissAfterConfirmation: () -> Void
}

struct ProjectSessionActions {
    let openHere: (ProjectSessionReference) -> Void
    let openInNewTile: (ProjectSessionReference) -> Void
    let create: () -> Void
    let createInProject: (PersistedProject) -> Void
    let authenticate: () -> Void
    let systemCheck: () -> Void
    let changeAccount: () -> Void
    let changePermissions: () -> Void
    let changeMemory: () -> Void
    let isDictating: Bool
    let canDictate: Bool
    let dictate: () -> Void
    let repairWorkingDirectory: () -> Void
    let retryLocalProcess: () -> Void
    let refreshCatalog: () -> Void
    let reconnect: () -> Void
    let closeTile: () -> Void
    let stop: () -> Void
    let fork: (ProjectSessionReference) -> Void
    let handoff: (ProjectSessionReference) -> Void
    let rename: (ProjectSessionReference) -> Void
    let archive: (ProjectSessionReference) -> Void
    let unarchive: (ProjectSessionReference) -> Void
    let unarchiveAndOpen: (ProjectSessionUnarchiveAndOpenRequest) -> Void
    var summarize: () -> Void = {}
    var minimize: () -> Void = {}
    var refreshTerminal: (() -> Void)?
    var scheduleAction: (() -> Void)?
    /// Opens the worktree review of the tile's checkout; nil where none applies.
    var reviewChanges: (() -> Void)?
    var keyboardDiagnostics: TerminalKeyboardDiagnosticController?
    var goalControl: SessionGoalControl?
    let unarchiveState: (ProjectSessionReference) -> ProjectSessionUnarchiveState
}

extension ProjectSessionActions {
    func selecting(_ project: PersistedProject) -> ProjectSessionActions {
        ProjectSessionActions(
            openHere: openHere,
            openInNewTile: openInNewTile,
            create: { createInProject(project) },
            createInProject: createInProject,
            authenticate: authenticate,
            systemCheck: systemCheck,
            changeAccount: changeAccount,
            changePermissions: changePermissions,
            changeMemory: changeMemory,
            isDictating: isDictating,
            canDictate: canDictate,
            dictate: dictate,
            repairWorkingDirectory: repairWorkingDirectory,
            retryLocalProcess: retryLocalProcess,
            refreshCatalog: refreshCatalog,
            reconnect: reconnect,
            closeTile: closeTile,
            stop: stop,
            fork: fork,
            handoff: handoff,
            rename: rename,
            archive: archive,
            unarchive: unarchive,
            unarchiveAndOpen: unarchiveAndOpen,
            summarize: summarize,
            minimize: minimize,
            refreshTerminal: refreshTerminal,
            scheduleAction: scheduleAction,
            reviewChanges: reviewChanges,
            keyboardDiagnostics: keyboardDiagnostics,
            goalControl: goalControl,
            unarchiveState: unarchiveState,
        )
    }
}
