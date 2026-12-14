import CoreDomain
import Foundation

public enum SessionRuntimeOperation: String, CaseIterable, Codable, Sendable {
    case resume, fork, steer, questions, persistence, modelChange
}

public enum SessionRuntimeCapabilityAvailability: String, Codable, Sendable {
    case supported, experimental, unsupported, unknown
}

public enum SessionRuntimeCapabilityReason: String, Codable, Sendable {
    case nativeMethodMissing, nativeSchemaUnavailable, nativeQuestionsUnverified
    case persistenceNeedsSessionEvidence, adapterRouteUnavailable
}

public struct SessionRuntimeExecutableRevision: Equatable, Sendable {
    public let path: String
    public let device: UInt64
    public let inode: UInt64
    public let size: UInt64
    public let modificationTime: TimeInterval

    public init(path: String, device: UInt64, inode: UInt64, size: UInt64, modificationTime: TimeInterval) {
        self.path = path
        self.device = device
        self.inode = inode
        self.size = size
        self.modificationTime = modificationTime
    }
}

public struct SessionRuntimeCapability: Equatable, Sendable {
    public let operation: SessionRuntimeOperation
    public let availability: SessionRuntimeCapabilityAvailability
    public let reason: SessionRuntimeCapabilityReason?
    public let nativeMethods: [String]

    public init(
        operation: SessionRuntimeOperation, availability: SessionRuntimeCapabilityAvailability,
        reason: SessionRuntimeCapabilityReason? = nil, nativeMethods: [String] = [],
    ) {
        self.operation = operation
        self.availability = availability
        self.reason = reason
        self.nativeMethods = nativeMethods
    }
}

/// Engine capabilities are separate from the model provider and account's model catalog.
/// A schema describes protocol support; persistence is proved by the selected native session.
public struct SessionRuntimeCapabilitySnapshot: Equatable, Sendable {
    public let accountID: AccountID
    public let engineID: String
    public let executable: SessionRuntimeExecutableRevision?
    public let cliVersion: String?
    public let observedAt: Date
    public let capabilities: [SessionRuntimeCapability]

    public init(
        accountID: AccountID, engineID: String, executable: SessionRuntimeExecutableRevision?,
        cliVersion: String?, observedAt: Date = Date(), capabilities: [SessionRuntimeCapability],
    ) {
        self.accountID = accountID
        self.engineID = engineID
        self.executable = executable
        self.cliVersion = cliVersion
        self.observedAt = observedAt
        self.capabilities = capabilities
    }

    public func capability(for operation: SessionRuntimeOperation) -> SessionRuntimeCapability {
        capabilities.first { $0.operation == operation }
            ?? .init(operation: operation, availability: .unknown, reason: .adapterRouteUnavailable)
    }
}

/// Optional read-only companion to the existing commander. No account login or model turn.
public protocol SessionRuntimeCapabilityReading: Sendable {
    func runtimeCapabilities() async throws -> SessionRuntimeCapabilitySnapshot
}
