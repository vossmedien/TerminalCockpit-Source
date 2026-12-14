import Foundation

/// Existing server identity only. No endpoint, token, environment or process-start operation.
public struct CodexServerProcessObservation: Equatable, Sendable {
    public enum State: String, Sendable {
        case observed
        case unobserved
        case unavailable
        case transitioning
    }

    public struct Identity: Equatable, Sendable {
        public let processIdentifier: Int32
        public let seconds: UInt64
        public let microseconds: UInt64
    }

    public let runtimeIdentifier: String
    public let isPersistent: Bool
    public let revision: Int
    public let state: State
    public let identity: Identity?

    static func capture(
        _ stored: CodexManagedProcessIdentity?, runtimeIdentifier: String,
        isPersistent: Bool, revision: Int, transitioning: Bool,
    ) -> Self {
        let state: State
        var identity: Identity?
        if transitioning {
            state = .transitioning
        } else if let stored {
            if CodexManagedProcessIdentity.capture(stored.pid) == stored {
                state = .observed
                identity = Identity(
                    processIdentifier: stored.pid, seconds: stored.seconds, microseconds: stored.microseconds,
                )
            } else {
                state = .unavailable
            }
        } else {
            state = .unobserved
        }
        return Self(
            runtimeIdentifier: runtimeIdentifier, isPersistent: isPersistent,
            revision: revision, state: state, identity: identity,
        )
    }
}

extension CodexPersistentAppServer {
    func observeExistingProcess() -> CodexServerProcessObservation {
        .capture(
            identity, runtimeIdentifier: runtimeIdentifier, isPersistent: true,
            revision: generation, transitioning: stopping || detaching || pending != nil,
        )
    }
}
