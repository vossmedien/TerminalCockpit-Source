import CoreDomain
import Foundation

/// When each scope stop was taken. The origin alone left 423 locks without an age, 329 of them on closed
/// tiles (17.11.2026, TC#117): nobody could tell an old leftover from a fresh stop.
struct CockpitScopeStopTimes: Codable, Equatable, Sendable {
    var sessions: [SessionID: Date] = [:]
    var projects: [ProjectID: Date] = [:]

    enum CodingKeys: String, CodingKey { case sessions, projects }

    var isEmpty: Bool {
        sessions.isEmpty && projects.isEmpty
    }
}

extension CockpitScopeStopTimes {
    /// Display data only: an unreadable entry must never turn the whole latch unreadable (everything stopped).
    init(from decoder: Decoder) throws {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        sessions = (try? values?.decode([SessionID: Date].self, forKey: .sessions)) ?? [:]
        projects = (try? values?.decode([ProjectID: Date].self, forKey: .projects)) ?? [:]
    }
}

extension CockpitScopeStopLatch.State {
    /// The user's own STOP is never relabelled by a later control or inactivity stop of the same scope: its
    /// origin is what keeps a closed tile's lock until the user lifts it. An unknown origin still replaces it
    /// (honest display); the closed-tile sweep keeps a lock without origin as well.
    mutating func recordStopOriginKeepingUser(
        _ origin: CockpitStopOrigin?, sessions locked: Set<SessionID>, project: ProjectID?,
    ) {
        let user = CockpitStopOrigin.user.rawValue
        let automatic = origin == .control || origin == .inactivity
        let relabelled = locked.filter { origins?.sessions[$0] != user || !automatic }
        let keepsProject = project.map { origins?.projects[$0] == user && automatic } ?? false
        recordStopOrigin(origin, sessions: relabelled, project: keepsProject ? nil : project)
    }

    /// Every lock, with or without an origin, takes its time; a new stop of a stopped scope takes the new one.
    mutating func recordStopTimes(sessions locked: Set<SessionID>, project: ProjectID?, at now: Date = Date()) {
        var times = lockedAt ?? .init()
        for session in locked {
            times.sessions[session] = now
        }
        if let project {
            times.projects[project] = now
        }
        lockedAt = times.isEmpty ? nil : times
    }

    mutating func removeProvenance(sessions released: Set<SessionID>, project: ProjectID?) {
        removeStopOrigins(sessions: released, project: project)
        guard var times = lockedAt else { return }
        for session in released {
            times.sessions[session] = nil
        }
        if let project {
            times.projects[project] = nil
        }
        lockedAt = times.isEmpty ? nil : times
    }

    /// A tile kept locked when its project's stop is lifted keeps that stop's origin and time.
    mutating func retainProvenance(project: ProjectID, sessions retained: Set<SessionID>) {
        retainStopOrigins(project: project, sessions: retained)
        guard var times = lockedAt else { return }
        let inherited = times.projects.removeValue(forKey: project)
        for session in retained where !sessions.contains(session) {
            times.sessions[session] = inherited
        }
        lockedAt = times.isEmpty ? nil : times
    }
}

extension CockpitScopeStopLatch {
    /// When the stop that holds this tile was taken: its own, else its project's; nil for a stop from before
    /// times were kept.
    func stoppedSince(session: SessionID, project: ProjectID? = nil) -> Date? {
        guard !loadFailed else { return nil }
        if let project = project ?? projectOf(session), state.projects.contains(project) {
            return state.lockedAt?.projects[project]
        }
        return state.sessions.contains(session) ? state.lockedAt?.sessions[session] : nil
    }

    /// Locks a closed tile no longer needs: a closed tile runs nothing, and its lock only kept it from switches
    /// and resumes after a later reopen. Only the Cockpit's own stops go (control, inactivity); the user's
    /// STOP and a legacy stop without origin stay until the user lifts them (explicit release).
    nonisolated static func closedTileLocks(_ state: State, open: Set<SessionID>) -> Set<SessionID> {
        let automatic: Set<String> = [CockpitStopOrigin.control.rawValue, CockpitStopOrigin.inactivity.rawValue]
        return state.sessions.subtracting(open).filter {
            state.origins?.sessions[$0].map(automatic.contains) == true
        }
    }

    /// Drops those locks in one verified write. Refuses an empty open set (before the workspace is known).
    @discardableResult
    func releaseClosedTiles(open: Set<SessionID>) -> Int {
        guard !loadFailed, persistenceErrorType == nil, !open.isEmpty else { return 0 }
        let closed = Self.closedTileLocks(state, open: open)
        guard !closed.isEmpty, (try? release(sessions: closed, project: nil)) != nil else { return 0 }
        return closed.count
    }
}

@MainActor
enum CockpitClosedTileStopSweep {
    static let interval: TimeInterval = 10 * 60
    static var lastRun = Date.distantPast
}

extension CockpitRootView {
    /// Every ten minutes, and once early after start: closed tiles leave the stop latch (TC#117). Project stops,
    /// open or running tiles and the user's own session stops stay.
    func releaseClosedTileStopLocks(now: Date = Date()) {
        guard isPrimaryWindow, didBootstrapWorkspace, !workspaceSessions.isEmpty,
              now.timeIntervalSince(CockpitClosedTileStopSweep.lastRun) >= CockpitClosedTileStopSweep.interval
        else { return }
        CockpitClosedTileStopSweep.lastRun = now
        let open = Set(workspaceSessions.filter {
            workspaceTiles.isVisible($0.id) || runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }.map(\.id))
        let released = CockpitScopeStopLatch.shared.releaseClosedTiles(open: open)
        guard released > 0 else { return }
        CockpitOrchestrationLog.logger.notice("scope stop: released \(released) locks of closed tiles")
    }
}
