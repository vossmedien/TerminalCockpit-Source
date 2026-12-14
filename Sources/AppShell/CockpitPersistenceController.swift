import CoreDomain
import Diagnostics
import Foundation
import Observation
import PersistenceAPI

struct CockpitRestoredWorkspace {
    let workspace: PersistedWorkspace
    let layout: PersistedWindowLayout
}

struct WorkspacePersistenceFailure: Equatable {
    let message: String
    let nextAction: String
}

@MainActor
@Observable
final class CockpitPersistenceController {
    private let persistence: (any AppPersistence)?
    private let diagnostics: DiagnosticStore?
    private(set) var didRestore = false
    private(set) var restoreFailure: WorkspacePersistenceFailure?
    private(set) var sessionReferences: [PersistedSessionReference] = []
    private var restoredWorkspace = PersistedWorkspace()
    private var layout: PersistedWindowLayout
    private var pendingLayoutTask: Task<Void, Never>?

    init(persistence: (any AppPersistence)?, diagnostics: DiagnosticStore?) {
        self.persistence = persistence
        self.diagnostics = diagnostics
        layout = Self.defaultLayout(mode: .expanded)
    }

    /// Worker completions live in the same database, outside the orchestration document.
    var completionStore: (any WorkerCompletionPersistence)? {
        persistence as? any WorkerCompletionPersistence
    }

    func restore(initialMode: SidebarPresentationMode, windowID: UUID) async -> CockpitRestoredWorkspace {
        guard !didRestore else {
            return CockpitRestoredWorkspace(workspace: restoredWorkspace, layout: layout)
        }
        let startedAt = ContinuousClock.now
        do {
            if let workspace = try await persistence?.loadWorkspace() {
                return try await completeRestore(
                    workspace,
                    initialMode: initialMode,
                    windowID: windowID,
                    startedAt: startedAt,
                )
            }
        } catch {
            restoreFailure = WorkspacePersistenceFailure(
                message: error.localizedDescription,
                nextAction: String(
                    localized: "Sichere die Datenbank, prüfe ein vorhandenes Backup und starte ",
                    bundle: .main,
                )
                    + String(localized: "die Wiederherstellung danach erneut.", bundle: .main),
            )
            try? await record(name: "workspace-restore-failed", level: .error, message: error.localizedDescription)
        }
        layout = Self.defaultLayout(mode: persisted(initialMode), id: windowID)
        didRestore = true
        return CockpitRestoredWorkspace(workspace: PersistedWorkspace(), layout: layout)
    }

    @discardableResult
    func persist(
        sessions: [WorkspaceSession],
        tiles: [PersistedWorkspaceTile],
    ) async -> Bool {
        guard didRestore else { return false }
        let references = sessions.map(\.savedReference)
        guard let persistence else {
            sessionReferences = references
            return true
        }
        do {
            try await persistence.replaceSessionReferences(references, tiles: tiles)
            sessionReferences = references
            return true
        } catch {
            try? await record(
                name: "session-references-save-failed",
                level: .error,
                message: error.localizedDescription,
            )
            return false
        }
    }

    /// A move has already committed this reference; acknowledge it without another workspace write.
    func acknowledgeSessionProjectMove(_ committed: PersistedSessionReference) {
        if let index = sessionReferences.firstIndex(where: { $0.id == committed.id }) {
            sessionReferences[index] = committed
        } else {
            sessionReferences.append(committed)
        }
    }

    func recordWorkspaceUsable(duration: Duration, sessionCount: Int) async {
        try? await record(
            name: "workspace-usable",
            level: .info,
            metadata: [
                "duration_ms": formattedMilliseconds(duration),
                "session_count": String(sessionCount),
            ],
        )
    }

    func scheduleLayoutPersist(
        sidebarMode: SidebarPresentationMode,
        selectedProjectID: ProjectID?,
        focusedSessionID: SessionID?,
        frame: CGRect?,
        sessionTileLayouts: [PersistedSessionTileLayout],
    ) {
        guard didRestore else { return }
        updateLayout(
            sidebarMode: sidebarMode,
            selectedProjectID: selectedProjectID,
            focusedSessionID: focusedSessionID,
            frame: frame,
            sessionTileLayouts: sessionTileLayouts,
        )
        pendingLayoutTask?.cancel()
        pendingLayoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self?.saveLayout()
        }
    }

    func saveLayout() async {
        guard didRestore, let persistence else { return }
        do {
            try await persistence.upsertWindowLayout(layout)
        } catch {
            try? await record(name: "workspace-save-failed", level: .error, message: error.localizedDescription)
        }
    }
}

private extension CockpitPersistenceController {
    func completeRestore(
        _ workspace: PersistedWorkspace,
        initialMode: SidebarPresentationMode,
        windowID: UUID,
        startedAt: ContinuousClock.Instant,
    ) async throws -> CockpitRestoredWorkspace {
        restoreFailure = nil
        restoredWorkspace = workspace
        sessionReferences = workspace.sessions
        let matchingLayout = workspace.windows.first { $0.id == windowID }
        layout = matchingLayout
            ?? Self.migratedLayout(
                from: workspace.windows.count == 1 ? workspace.windows.first : nil,
                id: windowID,
                mode: persisted(initialMode),
            )
        didRestore = true
        if matchingLayout == nil {
            try await persistence?.upsertWindowLayout(layout)
            try await record(name: "workspace-window-created", level: .info)
        }
        try await record(
            name: "workspace-restored",
            level: .info,
            metadata: [
                "duration_ms": formattedMilliseconds(startedAt.duration(to: .now)),
                "project_count": String(workspace.projects.count),
                "session_count": String(workspace.sessions.count),
            ],
        )
        return CockpitRestoredWorkspace(workspace: workspace, layout: layout)
    }

    func updateLayout(
        sidebarMode: SidebarPresentationMode,
        selectedProjectID: ProjectID?,
        focusedSessionID: SessionID?,
        frame: CGRect?,
        sessionTileLayouts: [PersistedSessionTileLayout],
    ) {
        layout.sidebarMode = persisted(sidebarMode)
        layout.selectedProjectID = selectedProjectID
        layout.focusedSessionID = focusedSessionID
        layout.sessionTileLayouts = sessionTileLayouts
        guard let frame, frame.width > 0, frame.height > 0 else { return }
        layout.originX = frame.origin.x
        layout.originY = frame.origin.y
        layout.width = frame.width
        layout.height = frame.height
    }

    func persisted(_ mode: SidebarPresentationMode) -> PersistedSidebarMode {
        switch mode {
        case .expanded: .expanded
        case .compact: .compact
        case .hidden: .hidden
        }
    }

    func record(
        name: String,
        level: DiagnosticLevel,
        message: String = "",
        metadata: [String: String] = [:],
    ) async throws {
        guard let diagnostics else { return }
        try await diagnostics.record(DiagnosticEvent(
            level: level,
            category: DiagnosticCategory.persistence.rawValue,
            name: name,
            message: message,
            metadata: metadata,
        ))
    }

    func formattedMilliseconds(_ duration: Duration) -> String {
        let parts = duration.components
        let milliseconds = (Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 1000
        return String(format: "%.3f", milliseconds)
    }

    static func defaultLayout(mode: PersistedSidebarMode, id: UUID = UUID()) -> PersistedWindowLayout {
        PersistedWindowLayout(
            id: id,
            sidebarMode: mode,
            originX: 0,
            originY: 0,
            width: 1120,
            height: 720,
        )
    }

    static func migratedLayout(
        from legacy: PersistedWindowLayout?,
        id: UUID,
        mode: PersistedSidebarMode,
    ) -> PersistedWindowLayout {
        guard let legacy else { return defaultLayout(mode: mode, id: id) }
        return PersistedWindowLayout(
            id: id,
            sidebarMode: legacy.sidebarMode,
            selectedProjectID: legacy.selectedProjectID,
            focusedSessionID: legacy.focusedSessionID,
            originX: legacy.originX,
            originY: legacy.originY,
            width: legacy.width,
            height: legacy.height,
            sessionTileLayouts: legacy.sessionTileLayouts,
        )
    }
}

extension SidebarPresentationMode {
    init(_ persisted: PersistedSidebarMode) {
        self = switch persisted {
        case .expanded: .expanded
        case .compact: .compact
        case .hidden: .hidden
        }
    }
}
