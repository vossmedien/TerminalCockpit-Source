import CockpitInboxFeature
import CoreDomain
import Observation
import ReleaseChannelFeature
import SessionInsightFeature
import SwiftUI

/// One session's or project's slice of `WorkerActivity.Entry` as its own `@Observable` value.
@MainActor
@Observable
final class WorkerActivitySlice {
    private(set) var entries: [WorkerActivity.Entry] = []

    func update(_ next: [WorkerActivity.Entry]) {
        if entries != next {
            entries = next
        }
    }
}

/// Stable per-window `@Observable` lookup passed once through `\.workerActivity`. Only readers
/// whose session/project slice actually changed re-render when background activity updates.
@MainActor
@Observable
final class WorkerActivityLookup {
    private(set) var allEntries: [WorkerActivity.Entry] = []
    private(set) var projectNames: [ProjectID: String] = [:]
    private(set) var reservedTrailingWidth: CGFloat = 0
    @ObservationIgnored private var sessionSlices: [SessionID: WorkerActivitySlice] = [:]
    @ObservationIgnored private var projectSlices: [ProjectID: WorkerActivitySlice] = [:]
    @ObservationIgnored var openSession: (SessionID) -> Void = { _ in }
    @ObservationIgnored var openItem: (SessionID, SessionBackgroundWork.Item) -> Void = { _, _ in }
    @ObservationIgnored var openOverview: () -> Void = {}
    @ObservationIgnored var openAgents: () -> Void = {}

    func update(
        entries: [WorkerActivity.Entry],
        projectNames: [ProjectID: String],
        reservedTrailingWidth: CGFloat,
        activeSessionIDs: Set<SessionID>? = nil,
        activeProjectIDs: Set<ProjectID>? = nil,
    ) {
        updateSessionSlices(entries, activeIDs: activeSessionIDs)
        updateProjectSlices(entries, activeIDs: activeProjectIDs)
        if allEntries != entries {
            allEntries = entries
        }
        if self.projectNames != projectNames {
            self.projectNames = projectNames
        }
        if self.reservedTrailingWidth != reservedTrailingWidth {
            self.reservedTrailingWidth = reservedTrailingWidth
        }
    }

    func entries(forSession id: SessionID) -> [WorkerActivity.Entry] {
        slice(for: id, in: &sessionSlices).entries
    }

    func entries(forProject id: ProjectID) -> [WorkerActivity.Entry] {
        slice(for: id, in: &projectSlices).entries
    }

    func entries(for scope: WorkerActivity.Scope) -> [WorkerActivity.Entry] {
        switch scope {
        case .all: allEntries
        case let .project(id): entries(forProject: id)
        case let .session(id): entries(forSession: id)
        case let .workers(parent): entries(forSession: parent).filter { $0.kind == .worker && $0.parentID == parent }
        }
    }

    func parentID(forWorkerIDs ids: Set<SessionID>) -> SessionID? {
        allEntries.first { $0.kind == .worker && ids.contains($0.sessionID) }?.parentID
    }

    private func slice<Key: Hashable>(
        for key: Key, in storage: inout [Key: WorkerActivitySlice],
    ) -> WorkerActivitySlice {
        if let existing = storage[key] {
            return existing
        }
        let created = WorkerActivitySlice()
        storage[key] = created
        return created
    }

    private func updateSessionSlices(_ entries: [WorkerActivity.Entry], activeIDs: Set<SessionID>?) {
        var grouped: [SessionID: [WorkerActivity.Entry]] = [:]
        for entry in entries {
            let ownerID: SessionID = if entry.kind == .worker, let parentID = entry.parentID {
                parentID
            } else {
                entry.sessionID
            }
            grouped[ownerID, default: []].append(entry)
        }
        for id in Set(sessionSlices.keys).union(grouped.keys) {
            let next = grouped[id] ?? []
            let current = slice(for: id, in: &sessionSlices)
            current.update(next)
            if let activeIDs, !activeIDs.contains(id), next.isEmpty, current.entries.isEmpty {
                sessionSlices[id] = nil
            }
        }
    }

    private func updateProjectSlices(_ entries: [WorkerActivity.Entry], activeIDs: Set<ProjectID>?) {
        var grouped: [ProjectID: [WorkerActivity.Entry]] = [:]
        for entry in entries {
            if let projectID = entry.projectID {
                grouped[projectID, default: []].append(entry)
            }
        }
        for id in Set(projectSlices.keys).union(grouped.keys) {
            let next = grouped[id] ?? []
            let current = slice(for: id, in: &projectSlices)
            current.update(next)
            if let activeIDs, !activeIDs.contains(id), next.isEmpty, current.entries.isEmpty {
                projectSlices[id] = nil
            }
        }
    }
}

extension CockpitRootView {
    /// The activity of every tile, from the worker links, background work and live statuses already
    /// in memory. Closed tiles keep their project and title for their background work; a closed
    /// worker stays listed as ended.
    func workerActivityEntries(
        statuses: [SessionID: SessionStatus], background: [SessionID: SessionBackgroundWork],
    ) -> [WorkerActivity.Entry] {
        let sessions = workspaceSessions.map { session in
            let isOpen = workspaceTiles.isVisible(session.id)
            return WorkerActivity.SessionFacts(
                id: session.id, projectID: session.projectID, title: session.session,
                model: session.model == "Standardmodell" ? nil : session.model,
                status: isOpen ? statuses[session.id] : nil, isOpen: isOpen,
            )
        }
        return WorkerActivity.entries(
            sessions: sessions, links: CockpitWorkerLinks.shared.links, background: background,
            roles: CockpitSessionRoles.shared.roles.mapValues(\.name),
        )
    }

    /// Each window's stable observable lookup; its reference never changes on `CockpitRootActivityRegion`,
    /// so only views reading a changed session/project slice re-render.
    static var workerActivityLookups: [UUID: WorkerActivityLookup] = [:]

    func workerActivityContext(
        entries: [WorkerActivity.Entry], projectNames: [ProjectID: String],
    ) -> WorkerActivityContext {
        let activeWindows = windowRegistry.registeredWindowIDs
        if !activeWindows.isEmpty {
            Self.workerActivityLookups = Self.workerActivityLookups.filter {
                activeWindows.contains($0.key) || $0.key == currentWindowID
            }
        }
        let lookup = Self.workerActivityLookups[currentWindowID] ?? WorkerActivityLookup()
        Self.workerActivityLookups[currentWindowID] = lookup
        lookup.openSession = { id in
            guard let session = workspaceSessions.first(where: { $0.id == id }) else { return }
            focus(session)
        }
        lookup.openItem = { sessionID, item in subagentViewer.open(sessionID: sessionID, item: item) }
        lookup.openOverview = { LeitstandSetting.openDashboard() }
        lookup.openAgents = { jevActivityBinding.wrappedValue = true }
        let visibleCards = isPrimaryWindow
            ? questionCenter.questions.count { !questionCenter.isPresentationSnoozed($0) }
            : 0
        lookup.update(
            entries: entries,
            projectNames: projectNames,
            reservedTrailingWidth: WorkerActivityContext.reservedWidth(visibleQuestionCards: visibleCards),
            activeSessionIDs: Set(workspaceSessions.map(\.id)),
            activeProjectIDs: Set(projectController.projects.map(\.id)).union(projectNames.keys),
        )
        return WorkerActivityContext(lookup: lookup)
    }
}
