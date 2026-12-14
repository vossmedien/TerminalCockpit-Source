import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// Display provenance; no origin grants a permit, restore claim, or automatic start. One narrow use:
/// a closed lead tile drops a `control` lock (`releaseClosedLeadLock`, ADR 0055 point 18).
enum CockpitStopOrigin: String, Codable, Hashable, Sendable {
    case user
    case control
    case inactivity
}

struct CockpitScopeStopOrigins: Codable, Equatable, Sendable {
    var sessions: [SessionID: String] = [:]
    var projects: [ProjectID: String] = [:]

    enum CodingKeys: String, CodingKey { case sessions, projects }

    var isEmpty: Bool {
        sessions.isEmpty && projects.isEmpty
    }
}

extension CockpitScopeStopOrigins {
    init(from decoder: Decoder) throws {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        sessions = (try? values?.decode([SessionID: String].self, forKey: .sessions)) ?? [:]
        projects = (try? values?.decode([ProjectID: String].self, forKey: .projects)) ?? [:]
    }
}

extension CockpitScopeStopLatch.State {
    mutating func recordStopOrigin(_ origin: CockpitStopOrigin?, sessions: Set<SessionID>, project: ProjectID?) {
        guard origins != nil || origin != nil else { return }
        var next = origins ?? .init()
        for session in sessions {
            next.sessions[session] = origin?.rawValue
        }
        if let project {
            next.projects[project] = origin?.rawValue
        }
        origins = next.isEmpty ? nil : next
    }

    mutating func removeStopOrigins(sessions: Set<SessionID>, project: ProjectID?) {
        recordStopOrigin(nil, sessions: sessions, project: project)
    }

    mutating func retainStopOrigins(project: ProjectID, sessions retained: Set<SessionID>) {
        guard var next = origins else { return }
        let inherited = next.projects.removeValue(forKey: project)
        for session in retained where !sessions.contains(session) {
            next.sessions[session] = inherited
        }
        origins = next.isEmpty ? nil : next
    }
}

extension CockpitScopeStopLatch {
    /// An unknown higher-level stop must not inherit a lower scope's known origin.
    func stopOrigin(
        session: SessionID?, project: ProjectID? = nil, global: CockpitGlobalStopPolicy = .shared,
    ) -> CockpitStopOrigin? {
        if global.isStopped {
            return global.stopOrigin
        }
        guard !loadFailed, persistenceErrorType == nil else { return nil }
        if let project = project ?? session.flatMap(projectOf), state.projects.contains(project) {
            return state.origins?.projects[project].flatMap { CockpitStopOrigin(rawValue: $0) }
        }
        guard let session, state.sessions.contains(session) else { return nil }
        return state.origins?.sessions[session].flatMap { CockpitStopOrigin(rawValue: $0) }
    }

    /// The stop line of "Warum dieser Status?". A global stop holds no scope latch, yet the sidebar
    /// names its cause, so the explanation names it too.
    func stopCause(
        scopeStopped: Bool, session: SessionID, project: ProjectID, global: CockpitGlobalStopPolicy = .shared,
    ) -> String? {
        guard scopeStopped || global.isStopped else { return nil }
        return ScopeStopLockBadge.title(origin: stopOrigin(session: session, project: project, global: global))
    }
}
