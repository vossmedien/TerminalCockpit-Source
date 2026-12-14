import CoreDomain
import Foundation
import Observation
import TerminalAPI

@MainActor
@Observable
public final class CockpitWindowRegistry {
    public private(set) var registeredWindowIDs: [UUID] = []
    private var sessionOwners: [SessionID: UUID] = [:]
    private var readyWindows = Set<UUID>()
    private var retiredPrimary: UUID?
    /// The hot sessions every loop, slot and view iterates. Closed, ended tiles without open work wait
    /// in `archivedSessions` (`SessionArchiveRule`, perf-1981 fix 3). A session missing here is not gone:
    /// whatever deletes, prunes, persists or reopens by absence reads `allWorkspaceSessions`.
    var workspaceSessions: [WorkspaceSession] = [] {
        didSet {
            joinedSessions = nil
            hotSessionsByID = Dictionary(workspaceSessions.map { ($0.id, $0) }) { first, _ in first }
        }
    }

    /// Archived sessions, in memory only: persisted and restored like any closed tile.
    private(set) var archivedSessions: [WorkspaceSession] = [] {
        didSet {
            joinedSessions = nil
            archivedSessionsByID = Dictionary(archivedSessions.map { ($0.id, $0) }) { first, _ in first }
        }
    }

    /// `allWorkspaceSessions`, joined once per change of either list. Joining on every read copied and
    /// released all ~1000 sessions per call: about 430 of 5601 busy main-thread samples at build 2015,
    /// mostly the worker-report authority checks of lead handbacks and project-lead upkeep (TC#72).
    @ObservationIgnored private var joinedSessions: [WorkspaceSession]?
    @ObservationIgnored private var hotSessionsByID: [SessionID: WorkspaceSession] = [:]
    @ObservationIgnored private var archivedSessionsByID: [SessionID: WorkspaceSession] = [:]
    /// When each session last came back hot. An operation that revived one may still be between two
    /// awaits; the archive pass leaves it hot for `CockpitSessionArchive.revivedGrace`.
    @ObservationIgnored private(set) var revivedAt: [SessionID: Date] = [:]

    var allWorkspaceSessions: [WorkspaceSession] {
        // Read both lists first: a reader in a body or `withObservationTracking` still observes them.
        let hot = workspaceSessions, archived = archivedSessions
        guard !archived.isEmpty else { return hot }
        if let joinedSessions {
            return joinedSessions
        }
        let joined = hot + archived
        joinedSessions = joined
        return joined
    }

    /// Whether a hot or archived session matches, without joining both lists into a new array first:
    /// a per-row check over `allWorkspaceSessions` copied every session each time (W4, build 2011).
    func containsSession(where matches: (WorkspaceSession) -> Bool) -> Bool {
        workspaceSessions.contains(where: matches) || archivedSessions.contains(where: matches)
    }

    func hotSession(for id: SessionID) -> WorkspaceSession? {
        hotSessionsByID[id]
    }

    func session(for id: SessionID) -> WorkspaceSession? {
        hotSessionsByID[id] ?? archivedSessionsByID[id]
    }

    func containsSession(_ id: SessionID) -> Bool {
        hotSessionsByID[id] != nil || archivedSessionsByID[id] != nil
    }

    @ObservationIgnored private var appRuntimeStore: WorkspaceSessionRuntimeStore?
    @ObservationIgnored private var preparations: [UUID: Task<Void, Never>] = [:]

    public init() {}

    /// Replaces the hot list; a session that comes back hot leaves the archive, so it is never kept twice.
    func replaceHotSessions(_ sessions: [WorkspaceSession]) {
        workspaceSessions = sessions
        guard !archivedSessions.isEmpty else { return }
        let hot = Set(sessions.map(\.id))
        if archivedSessions.contains(where: { hot.contains($0.id) }) {
            archivedSessions.removeAll { hot.contains($0.id) }
        }
    }

    /// A restore publishes the persisted workspace as a whole: everything is hot again until the next pass.
    func replaceAllSessions(_ sessions: [WorkspaceSession]) {
        archivedSessions = []
        workspaceSessions = sessions
    }

    /// Moves hot sessions into the archive; returns how many moved.
    @discardableResult
    func archive(_ ids: Set<SessionID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let moving = workspaceSessions.filter { ids.contains($0.id) }
        guard !moving.isEmpty else { return 0 }
        workspaceSessions.removeAll { ids.contains($0.id) }
        archivedSessions.append(contentsOf: moving)
        return moving.count
    }

    /// Brings archived sessions back into the hot list, in their archived order; returns how many came back.
    @discardableResult
    func unarchive(_ ids: Set<SessionID>) -> Int {
        guard !ids.isEmpty, !archivedSessions.isEmpty else { return 0 }
        let returning = archivedSessions.filter { ids.contains($0.id) }
        guard !returning.isEmpty else { return 0 }
        archivedSessions.removeAll { ids.contains($0.id) }
        workspaceSessions.append(contentsOf: returning)
        let now = Date()
        for session in returning {
            revivedAt[session.id] = now
        }
        return returning.count
    }

    /// Keeps a hot session out of the next archive passes for the grace, as if it had just been revived.
    func pinHot(_ id: SessionID, now: Date = Date()) {
        revivedAt[id] = now
    }

    /// Sessions revived within `grace` before `now`; older marks are dropped.
    func recentlyRevived(now: Date, grace: TimeInterval) -> Set<SessionID> {
        revivedAt = revivedAt.filter { now.timeIntervalSince($0.value) < grace }
        return Set(revivedAt.keys)
    }

    /// Archived sessions whose tile is visible again return to the hot list.
    func unarchiveVisible(in tiles: WorkspaceTileCollection) {
        guard !archivedSessions.isEmpty else { return }
        unarchive(Set(archivedSessions.lazy.filter { tiles.isVisible($0.id) }.map(\.id)))
    }

    /// Rolls a failed mutation back to both lists as they were.
    func restore(hot: [WorkspaceSession], archived: [WorkspaceSession]) {
        workspaceSessions = hot
        archivedSessions = archived
    }

    /// Removes sessions from both lists (tile cleanup, project removal, chat deletion).
    func removeSessions(where shouldRemove: (WorkspaceSession) -> Bool) {
        workspaceSessions.removeAll(where: shouldRemove)
        if !archivedSessions.isEmpty {
            archivedSessions.removeAll(where: shouldRemove)
        }
    }

    public func register(_ windowID: UUID) {
        guard !registeredWindowIDs.contains(windowID) else { return }
        registeredWindowIDs.append(windowID)
    }

    public func unregister(_ windowID: UUID) {
        registeredWindowIDs.removeAll { $0 == windowID }
        sessionOwners = sessionOwners.filter { $0.value != windowID }
        readyWindows.remove(windowID)
        if retiredPrimary == windowID {
            retiredPrimary = nil
        }
    }

    /// The environment owns this registry for the app lifetime, including zero visible windows.
    func sharedRuntimeStore(factory: TerminalSessionFactory?) -> WorkspaceSessionRuntimeStore {
        if let appRuntimeStore {
            return appRuntimeStore
        }
        let store = WorkspaceSessionRuntimeStore(sessions: [], factory: factory)
        appRuntimeStore = store
        return store
    }

    func isRetired(_ windowID: UUID) -> Bool {
        retiredPrimary == windowID
    }

    /// A closing primary keeps the existing maintenance owner until another window is ready.
    @discardableResult
    func retire(_ windowID: UUID) -> Bool {
        guard isPrimary(windowID) else { unregister(windowID); return false }
        retiredPrimary = windowID
        if let next = registeredWindowIDs.first(where: { $0 != windowID && readyWindows.contains($0) }) {
            activate(next, replacing: windowID)
            return false
        }
        return true
    }

    func markReady(_ windowID: UUID) {
        guard registeredWindowIDs.contains(windowID) else { return }
        readyWindows.insert(windowID)
        if let retiredPrimary, retiredPrimary != windowID {
            activate(windowID, replacing: retiredPrimary)
        }
    }

    func prepare(_ windowID: UUID, work: @escaping @MainActor () async -> Void) async {
        if let previous = preparations[windowID] {
            await previous.value; return
        }
        // View-task cancellation must not cancel restoration of already running native work.
        let task = Task { @MainActor in await work() }
        preparations[windowID] = task
        await task.value
        preparations[windowID] = nil
    }

    private func activate(_ next: UUID, replacing previous: UUID) {
        sessionOwners = sessionOwners.mapValues { $0 == previous ? next : $0 }
        unregister(previous)
        registeredWindowIDs.removeAll { $0 == next }
        registeredWindowIDs.insert(next, at: 0)
    }

    public func replaceWindowID(_ previousID: UUID, with currentID: UUID) {
        guard previousID != currentID else { return }
        guard let index = registeredWindowIDs.firstIndex(of: previousID) else {
            register(currentID)
            return
        }
        guard !registeredWindowIDs.contains(currentID) else {
            unregister(previousID)
            return
        }
        registeredWindowIDs[index] = currentID
        if readyWindows.remove(previousID) != nil {
            readyWindows.insert(currentID)
        }
        if retiredPrimary == previousID {
            retiredPrimary = currentID
        }
        sessionOwners = sessionOwners.mapValues { owner in
            owner == previousID ? currentID : owner
        }
    }

    public func isPrimary(_ windowID: UUID) -> Bool {
        registeredWindowIDs.first == windowID
    }

    @discardableResult
    public func claim(_ sessionID: SessionID, for windowID: UUID) -> Bool {
        guard isPrimary(windowID) else { return false }
        if let owner = sessionOwners[sessionID] {
            return owner == windowID
        }
        sessionOwners[sessionID] = windowID
        return true
    }

    public func release(_ sessionID: SessionID, for windowID: UUID) {
        guard sessionOwners[sessionID] == windowID else { return }
        sessionOwners[sessionID] = nil
    }

    public func releaseAll(for windowID: UUID) {
        sessionOwners = sessionOwners.filter { $0.value != windowID }
    }

    public func owner(of sessionID: SessionID) -> UUID? {
        sessionOwners[sessionID]
    }
}
