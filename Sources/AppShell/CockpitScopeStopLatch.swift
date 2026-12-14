import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation

/// The latch a stop acquires before any suspension: the global one, or one scope's.
@MainActor
protocol CockpitStopLatching: AnyObject {
    func beginStop() -> CockpitGlobalStopPolicy.Activation
    func beginStop(origin: CockpitStopOrigin?) -> CockpitGlobalStopPolicy.Activation
    func finishStop(_ id: UUID)
}

extension CockpitStopLatching {
    func beginStop(origin _: CockpitStopOrigin?) -> CockpitGlobalStopPolicy.Activation {
        beginStop()
    }
}

extension CockpitGlobalStopPolicy: CockpitStopLatching {}

enum CockpitScopeStopError: LocalizedError, Equatable {
    case scopeStopped
    case invalidPersistedLatch
    case persistenceReadbackMismatch
    case persistenceSynchronizationFailed

    /// Receipts showed "CockpitScopeStopError 0"; callers need the scope and the way out.
    var errorDescription: String? {
        switch self {
        case .scopeStopped:
            String(
                localized: "Projekt oder Session gestoppt; Freigabe im Cockpit oder per cockpit_project_stop_release.",
                bundle: .main,
            )
        case .invalidPersistedLatch, .persistenceReadbackMismatch, .persistenceSynchronizationFailed:
            String(localized: "Die Stoppsperre ist nicht lesbar gespeichert; alles bleibt gestoppt.", bundle: .main)
        }
    }
}

/// Persistent manual stops and separately proven inactivity parks. Only a bound owner can claim
/// a future park; legacy/manual stops require explicit user release. Release itself starts nothing.
@MainActor
@Observable
final class CockpitScopeStopLatch {
    struct State: Codable, Equatable, Sendable {
        var sessions: Set<SessionID> = []
        var projects: Set<ProjectID> = []
        var origins: CockpitScopeStopOrigins?
        var autoParks: [SessionID: CockpitAutoParkProof]?
        var lockedAt: CockpitScopeStopTimes?
    }

    static let persistenceName = "CockpitScopeStopLatch.v1"
    static let shared = CockpitScopeStopLatch(
        load: {
            guard let data = UserDefaults.cockpit.data(forKey: persistenceName) else {
                guard UserDefaults.cockpit.object(forKey: persistenceName) == nil else {
                    throw CockpitScopeStopError.invalidPersistedLatch
                }
                return State()
            }
            return try JSONDecoder().decode(State.self, from: data)
        },
        persist: { state in
            try UserDefaults.cockpit.set(JSONEncoder().encode(state), forKey: persistenceName)
            guard UserDefaults.cockpit.synchronize() else {
                throw CockpitScopeStopError.persistenceSynchronizationFailed
            }
        },
    )

    private(set) var state: State
    /// An unreadable record: which scopes were stopped is unknown, so every scope counts as stopped.
    private(set) var loadFailed = false
    private(set) var persistenceErrorType: String?
    /// The tile's project, supplied by the composition root, so a stopped project also covers tiles
    /// that open later.
    @ObservationIgnored var projectOf: @MainActor (SessionID) -> ProjectID? = { _ in nil }
    @ObservationIgnored private let load: @MainActor () throws -> State
    @ObservationIgnored private let persist: @MainActor (State) throws -> Void

    init(load: @escaping @MainActor () throws -> State, persist: @escaping @MainActor (State) throws -> Void) {
        self.load = load
        self.persist = persist
        do {
            state = try load()
            state.retainUnfinishedAutoParkLocks()
        } catch {
            state = State()
            loadFailed = true
            persistenceErrorType = String(reflecting: type(of: error))
        }
    }

    func blocks(session: SessionID?, project: ProjectID? = nil) -> Bool {
        guard !loadFailed else { return true }
        if let session, state.sessions.contains(session) {
            return true
        }
        guard let project = project ?? session.flatMap(projectOf) else { return false }
        return state.projects.contains(project)
    }

    func requireAllowed(session: SessionID?, project: ProjectID? = nil) throws {
        guard !blocks(session: session, project: project) else { throw CockpitScopeStopError.scopeStopped }
    }

    /// The global permit, once neither the global latch nor this target's scope holds it.
    func requireWorkAllowed(session: SessionID?, project: ProjectID?) throws -> CockpitGlobalStopPermit {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try requireAllowed(session: session, project: project)
        return permit
    }

    func isStopped(project: ProjectID) -> Bool {
        loadFailed || state.projects.contains(project)
    }

    func isStopped(session: SessionID) -> Bool {
        loadFailed || state.sessions.contains(session)
    }

    /// A tile click releases precisely its session; a project/global stop needs its own action.
    func releaseSession(_ session: SessionID, project: ProjectID) throws {
        guard !loadFailed, !state.projects.contains(project),
              !CockpitScopeStopCenter.shared.blocksRestore(session: session, project: project)
        else { throw CockpitScopeStopError.scopeStopped }
        try release(sessions: [session], project: nil)
    }

    /// Keep every stopped tile locked when removing its project gate; rendering cannot restart it.
    func releaseProject(_ project: ProjectID, retaining sessions: Set<SessionID>) throws {
        guard !loadFailed, !CockpitScopeStopCenter.shared.isStopping(.project(project))
        else { throw CockpitScopeStopError.scopeStopped }
        guard state.projects.contains(project) else { return }
        var next = state
        next.retainProvenance(project: project, sessions: sessions)
        next.sessions.formUnion(sessions)
        next.revokeAutoParks(sessions: sessions, project: project)
        next.projects.remove(project)
        try writeAndVerify(next)
        state = next
        persistenceErrorType = nil
    }

    /// Adds the stopped sessions and project before anything is stopped. A failed write keeps the
    /// lock in memory and is reported; it never lifts it.
    func lock(
        sessions: Set<SessionID>, project: ProjectID?, origin: CockpitStopOrigin?,
        autoPark: CockpitAutoParkProof? = nil,
    ) -> String? {
        state.recordStopOriginKeepingUser(origin, sessions: sessions, project: project)
        return lock(sessions: sessions, project: project, autoPark: autoPark)
    }

    func lock(
        sessions: Set<SessionID>, project: ProjectID?, autoPark: CockpitAutoParkProof? = nil,
    ) -> String? {
        var next = state
        next.revokeAutoParks(sessions: sessions, project: project)
        if let autoPark, project == nil, sessions == [autoPark.binding.sessionID],
           !loadFailed, persistenceErrorType == nil,
           !blocks(session: autoPark.binding.sessionID, project: autoPark.binding.projectID),
           !CockpitScopeStopCenter.shared.blocksRestore(
               session: autoPark.binding.sessionID, project: autoPark.binding.projectID,
           ) {
            next.autoParks = next.autoParks ?? [:]
            next.autoParks?[autoPark.binding.sessionID] = autoPark
        }
        next.sessions.formUnion(sessions)
        next.recordStopTimes(sessions: sessions, project: project)
        if let project {
            next.projects.insert(project)
        }
        state = next
        do {
            try writeAndVerify(next)
            persistenceErrorType = loadFailed ? persistenceErrorType : nil
        } catch {
            persistenceErrorType = String(reflecting: type(of: error))
        }
        return persistenceErrorType
    }

    /// Only after the user's explicit "Fortsetzen"; restore never calls this.
    func release(sessions: Set<SessionID>, project: ProjectID?) throws {
        var next = loadFailed ? State() : state
        next.sessions.subtract(sessions)
        next.removeProvenance(sessions: sessions, project: project)
        next.revokeAutoParks(sessions: sessions, project: project)
        if let project {
            next.projects.remove(project)
        }
        try writeAndVerify(next)
        state = next
        loadFailed = false
        persistenceErrorType = nil
    }

    /// A later explicit STOP wins even when its session was already latched or is restoring.
    @discardableResult
    func revokeAutoParks(sessions: Set<SessionID>, project: ProjectID?) -> String? {
        let affected = (state.autoParks ?? [:]).filter {
            ($0.value.phase != .revoked || persistenceErrorType != nil)
                && (sessions.contains($0.key) || (project != nil && $0.value.binding.projectID == project))
        }
        guard !affected.isEmpty else { return nil }
        return lock(sessions: sessions.union(affected.keys), project: project)
    }

    func autoPark(for session: SessionID) -> CockpitAutoParkProof? {
        guard !loadFailed, persistenceErrorType == nil else { return nil }
        return state.autoParks?[session]
    }

    /// Stop discovery/termination must succeed; an older completion never recreates revoked proof.
    func finishAutoPark(_ proof: CockpitAutoParkProof, confirmed: Bool) {
        guard confirmed, autoPark(for: proof.binding.sessionID) == proof, proof.phase == .parking else { return }
        var next = state, parked = proof
        parked.phase = .parked
        next.autoParks?[proof.binding.sessionID] = parked
        do {
            try writeAndVerify(next)
            state = next
        } catch { persistenceErrorType = String(reflecting: type(of: error)) }
    }

    /// Compare-and-release one future system park; no legacy/manual latch can enter this path.
    func beginAutoParkRestore(
        _ proof: CockpitAutoParkProof, owner: CockpitAutoParkProof.Owner,
    ) throws -> CockpitAutoParkProof {
        let id = proof.binding.sessionID
        guard proof.phase == .parked, proof.goal != nil, proof.owner == nil,
              autoPark(for: id) == proof, state.sessions.contains(id),
              !state.projects.contains(proof.binding.projectID),
              !CockpitScopeStopCenter.shared.blocksRestore(session: id, project: proof.binding.projectID)
        else { throw CockpitScopeStopError.scopeStopped }
        var next = state, claimed = proof
        claimed.phase = .restoring; claimed.owner = owner
        next.autoParks?[id] = claimed
        next.sessions.remove(id)
        try writeAndVerify(next)
        state = next
        return claimed
    }

    func finishAutoParkRestore(
        _ proof: CockpitAutoParkProof, process: CockpitAutoParkProof.Process,
    ) throws {
        guard autoPark(for: proof.binding.sessionID) == proof, proof.phase == .restoring,
              !blocks(session: proof.binding.sessionID, project: proof.binding.projectID)
        else { throw CockpitScopeStopError.scopeStopped }
        var next = state, restored = proof
        restored.phase = .restored; restored.process = process
        next.autoParks?[proof.binding.sessionID] = restored
        try writeAndVerify(next)
        state = next
    }

    /// An interrupted/uncertain restore keeps its claim and lock; it cannot start a second process.
    func holdAutoParkRestore(_ proof: CockpitAutoParkProof) {
        guard autoPark(for: proof.binding.sessionID) == proof, proof.phase == .restoring else { return }
        state.sessions.insert(proof.binding.sessionID)
        do { try writeAndVerify(state) }
        catch { persistenceErrorType = String(reflecting: type(of: error)) }
    }

    private func writeAndVerify(_ value: State) throws {
        try persist(value)
        guard try load() == value else { throw CockpitScopeStopError.persistenceReadbackMismatch }
    }
}

extension CockpitScopeStopLatch {
    /// Startup maintenance only: drop restart locks for sessions that no longer exist anywhere.
    /// Never lifts a project stop, never touches a known session and refuses an empty keep set.
    @discardableResult
    func pruneMissingSessions(keeping keep: Set<SessionID>) -> Int {
        guard !loadFailed, persistenceErrorType == nil, !keep.isEmpty else { return 0 }
        let stale = state.sessions.subtracting(keep)
        guard !stale.isEmpty else { return 0 }
        var next = state
        next.sessions.subtract(stale)
        next.removeProvenance(sessions: stale, project: nil)
        next.autoParks = (next.autoParks ?? [:]).filter { !stale.contains($0.key) }
        do {
            try writeAndVerify(next)
            state = next
            return stale.count
        } catch {
            persistenceErrorType = String(reflecting: type(of: error))
            return 0
        }
    }
}
