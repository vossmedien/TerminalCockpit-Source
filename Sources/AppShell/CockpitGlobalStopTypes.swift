import CockpitInboxFeature
import Foundation

/// Root supplies only identity-bound operations that preserve native threads, goals and history.
@MainActor
struct CockpitGlobalStopAction {
    enum Kind: String, Hashable, Sendable {
        case producer
        case frontend
        case backend
        case childJob
    }

    struct Identity: Hashable, Sendable {
        let kind: Kind
        /// Stable binding identity, not a display name or a bare PID.
        let binding: String
    }

    let id: Identity
    /// Must revalidate ownership and confirm termination, using the existing bounded stop port.
    let stop: @MainActor () async throws -> Void
}

@MainActor
struct CockpitGlobalStopActionSource {
    let id: String
    /// Root includes open and retained bindings; one failed source cannot hide the others.
    let discover: @MainActor () async throws -> [CockpitGlobalStopAction]
}

struct CockpitGlobalStopFailure: Equatable, Sendable {
    enum Stage: String, Sendable {
        case persistence
        case discovery
        case action
    }

    let stage: Stage
    let sourceID: String
    let actionID: CockpitGlobalStopAction.Identity?
    /// Error type only: native error bodies may contain private prompts or credentials.
    let errorType: String
}

struct CockpitGlobalStopReport: Equatable, Sendable {
    let startedAt: Date
    let finishedAt: Date
    let successfulActions: [CockpitGlobalStopAction.Identity]
    let failures: [CockpitGlobalStopFailure]
}
