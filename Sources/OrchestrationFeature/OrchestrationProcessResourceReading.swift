import CoreDomain
import Foundation

/// Optional feature-owned read port. Implementations must inspect existing runtimes only.
public protocol OrchestrationProcessResourceReading: Sendable {
    func existingProcessBindings() async -> OrchestrationProcessBindings
    func existingCoordinatorSourceBinding(
        accountID: AccountID, threadID: String,
    ) async -> OrchestrationCoordinatorSourceBinding?
}

public struct OrchestrationProcessBindings: Equatable, Sendable {
    public let sourceAvailable: Bool
    public let bindings: [OrchestrationProcessBinding]

    public init(sourceAvailable: Bool, bindings: [OrchestrationProcessBinding] = []) {
        self.sourceAvailable = sourceAvailable
        self.bindings = bindings
    }
}

public struct OrchestrationProcessBinding: Equatable, Sendable {
    public enum State: String, Sendable {
        case observed
        case unobserved
        case unavailable
        case transitioning
        case bindingChanged
    }

    public let accountID: AccountID
    /// Nil leaves ownership to contexts; an empty context list denotes coordinator infrastructure.
    public let sessionID: SessionID?
    public let contexts: [OrchestrationSessionIdentity]
    public let runtimeIdentifier: String
    public let revision: Int
    public let identity: OrchestrationObservedProcessIdentity?
    public let state: State

    public init(
        accountID: AccountID, sessionID: SessionID?, contexts: [OrchestrationSessionIdentity],
        runtimeIdentifier: String, revision: Int, identity: OrchestrationObservedProcessIdentity?, state: State,
    ) {
        self.accountID = accountID
        self.sessionID = sessionID
        self.contexts = contexts
        self.runtimeIdentifier = runtimeIdentifier
        self.revision = revision
        self.identity = identity
        self.state = state
    }
}

public struct OrchestrationObservedProcessIdentity: Equatable, Sendable {
    public let processIdentifier: Int32
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(processIdentifier: Int32, seconds: UInt64, microseconds: UInt64) {
        self.processIdentifier = processIdentifier
        self.seconds = seconds
        self.microseconds = microseconds
    }
}

public extension OrchestrationProcessResourceReading {
    func existingCoordinatorSourceBinding(
        accountID _: AccountID, threadID _: String,
    ) async -> OrchestrationCoordinatorSourceBinding? {
        nil
    }

    func existingProcessBindings() async -> OrchestrationProcessBindings {
        .init(sourceAvailable: false)
    }
}
