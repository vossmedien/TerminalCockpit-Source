import CoreDomain
import Foundation

/// Ephemeral invalidation of a move by the existing STOP executor; never releases a latch or grants work.
final class CockpitSessionProjectMoveStopFence: @unchecked Sendable {
    @MainActor private static var active: [UUID: CockpitSessionProjectMoveStopFence] = [:]
    private let request: SessionProjectMoveRequest
    private let lock = NSLock()
    private var stopped = false

    @MainActor static func begin(_ request: SessionProjectMoveRequest) -> CockpitSessionProjectMoveStopFence {
        let fence = CockpitSessionProjectMoveStopFence(request)
        active[request.id] = fence
        return fence
    }

    @MainActor static func end(_ request: SessionProjectMoveRequest) {
        active[request.id] = nil
    }

    @MainActor static func invalidate(sessions: Set<SessionID>, project: ProjectID?) {
        for fence in active.values where sessions.contains(fence.request.source.sessionID)
            || project == fence.request.source.projectID || project == fence.request.destination.projectID {
            fence.lock.withLock { fence.stopped = true }
        }
    }

    private init(_ request: SessionProjectMoveRequest) {
        self.request = request
    }

    func requireCurrent() throws {
        try lock.withLock {
            guard !stopped else { throw CockpitScopeStopError.scopeStopped }
        }
    }
}
