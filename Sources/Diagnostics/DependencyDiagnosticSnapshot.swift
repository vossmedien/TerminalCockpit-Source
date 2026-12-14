import Foundation

public enum DependencyDiagnosticKind: String, Codable, Sendable {
    case nativeRuntime, nativeDelivery, mailSource, companionRelay
}

/// Scope is the stable account/session/source/host ID, not configuration or credential text.
public struct DependencyDiagnosticKey: Codable, Equatable, Hashable, Sendable {
    public let kind: DependencyDiagnosticKind
    public let scopeID: String

    public init(kind: DependencyDiagnosticKind, scopeID: String) {
        self.kind = kind
        self.scopeID = scopeID
    }
}

public enum DependencyDiagnosticState: String, Codable, Sendable {
    case available, degraded, unavailable, disabled, unknown
}

public enum DependencyDiagnosticSource: String, Codable, Sendable {
    case nativeProtocol, nativeReceipt, mailReader, companionBridge, configuration
}

public enum DependencyDiagnosticReason: String, Codable, Sendable {
    case observed, notConfigured, accessDenied, disconnected, waiting, deliveryUnknown
    case missingObservation, staleObservation, invalidObservation, conflictingObservations, incompleteObservations
}

/// The caller supplies freshness from its existing source contract. There is no implicit probe or timeout policy.
public struct DependencyDiagnosticObservation: Equatable, Sendable {
    public let key: DependencyDiagnosticKey
    public let state: DependencyDiagnosticState
    public let source: DependencyDiagnosticSource
    public let reason: DependencyDiagnosticReason
    public let observedAt: Date
    public let expiresAt: Date

    public init(
        key: DependencyDiagnosticKey, state: DependencyDiagnosticState, source: DependencyDiagnosticSource,
        reason: DependencyDiagnosticReason, observedAt: Date, expiresAt: Date,
    ) {
        self.key = key
        self.state = state
        self.source = source
        self.reason = reason
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }
}

public struct DependencyDiagnosticRow: Codable, Equatable, Identifiable, Sendable {
    public var id: DependencyDiagnosticKey {
        key
    }

    public let key: DependencyDiagnosticKey
    public let state: DependencyDiagnosticState
    public let source: DependencyDiagnosticSource?
    public let reason: DependencyDiagnosticReason
    public let observedAt: Date?
    public let expiresAt: Date?

    public init(
        key: DependencyDiagnosticKey, state: DependencyDiagnosticState, source: DependencyDiagnosticSource?,
        reason: DependencyDiagnosticReason, observedAt: Date?, expiresAt: Date?,
    ) {
        self.key = key
        self.state = state
        self.source = source
        self.reason = reason
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }
}

/// Passive projection only; intentionally no overall green status that could hide an unknown source.
public struct DependencyDiagnosticSnapshot: Codable, Equatable, Sendable {
    public let capturedAt: Date
    public let rows: [DependencyDiagnosticRow]
    public let isTruncated: Bool

    public init(capturedAt: Date, rows: [DependencyDiagnosticRow], isTruncated: Bool) {
        self.capturedAt = capturedAt
        self.rows = rows
        self.isTruncated = isTruncated
    }
}
