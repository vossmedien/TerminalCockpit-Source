import CoreDomain
import Foundation

/// One scope's latch for the shared stop controller; the global latch stays untouched.
@MainActor
final class CockpitScopeStopActivation: CockpitStopLatching {
    private let latch: CockpitScopeStopLatch
    private let sessions: Set<SessionID>
    private let project: ProjectID?
    private let origin: CockpitStopOrigin?
    private let autoPark: CockpitAutoParkProof?

    init(
        latch: CockpitScopeStopLatch, sessions: Set<SessionID>, project: ProjectID?,
        origin: CockpitStopOrigin? = nil, autoPark: CockpitAutoParkProof? = nil,
    ) {
        self.latch = latch
        self.sessions = sessions
        self.project = project
        self.origin = origin
        self.autoPark = autoPark
    }

    func beginStop() -> CockpitGlobalStopPolicy.Activation {
        beginStop(origin: origin)
    }

    func beginStop(origin: CockpitStopOrigin?) -> CockpitGlobalStopPolicy.Activation {
        let proof = CockpitGlobalStopPolicy.shared.isStopped ? nil : autoPark
        return .init(
            id: UUID(),
            persistenceErrorType: latch.lock(sessions: sessions, project: project, origin: origin, autoPark: proof),
        )
    }

    func finishStop(_: UUID) {
        // Completion never releases a scope; a future park needs its separate original-owner claim.
    }
}
