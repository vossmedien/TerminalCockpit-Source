import Foundation

/// Owners are supplied from existing bindings. Sampling never creates or discovers sessions.
public struct ProcessResourceOwner: Codable, Equatable, Sendable {
    public let id: String
    public let projectID: String?
    public let sessionID: String?
    public let accountID: String?

    public init(id: String, projectID: String? = nil, sessionID: String? = nil, accountID: String? = nil) {
        self.id = id
        self.projectID = projectID
        self.sessionID = sessionID
        self.accountID = accountID
    }
}

public struct ProcessResourceRoot: Sendable {
    public let processIdentifier: Int32
    public let expectedStart: ProcessStartIdentity?
    public let ownerIDs: Set<String>

    /// Multiple owners on the same backend are shared, never apportioned speculatively.
    /// A missing expectedStart produces an explicit unbound-root issue, not an owner claim.
    public init(processIdentifier: Int32, expectedStart: ProcessStartIdentity?, ownerIDs: Set<String>) {
        self.processIdentifier = processIdentifier
        self.expectedStart = expectedStart
        self.ownerIDs = ownerIDs
    }
}

public struct ProcessResourceMetrics: Codable, Equatable, Sendable {
    /// macOS ps decaying average, up to one minute; 100 percent means one logical CPU.
    public let cpuPercent: Double
    /// Sum of per-process RSS, not unique physical memory (shared pages may repeat).
    public let rssKilobytes: Int
    public let processCount: Int
    /// Separate from RSS; nil if any contributing footprint was unavailable. Never add the two.
    public let footprintBytes: UInt64?

    public init(cpuPercent: Double, rssKilobytes: Int, processCount: Int, footprintBytes: UInt64? = nil) {
        self.cpuPercent = cpuPercent
        self.rssKilobytes = rssKilobytes
        self.processCount = processCount
        self.footprintBytes = footprintBytes
    }

    public func capacityPercent(logicalProcessorCount: Int) -> Double? {
        guard logicalProcessorCount > 0 else { return nil }
        return cpuPercent / Double(logicalProcessorCount)
    }
}

public struct ProcessResourceUsage: Codable, Equatable, Sendable {
    public let processIdentifier: Int32
    public let parentIdentifier: Int32
    public let startIdentity: ProcessStartIdentity?
    /// Nil metrics mean missing/changed native identity; they must not be displayed as zero.
    public let metrics: ProcessResourceMetrics?
    /// Nearest bound root wins over its containing App/Host tree. Empty means unassigned.
    public let ownerIDs: [String]

    public var isShared: Bool {
        ownerIDs.count > 1
    }
}

public struct ProcessResourceIssue: Codable, Equatable, Hashable, Sendable {
    public enum Reason: String, Codable, Hashable, Sendable {
        case missingRoot
        case unboundRoot
        case identityUnavailable
        case identityChanged
        case conflictingRootIdentity
    }

    public let processIdentifier: Int32
    public let reason: Reason
}

public struct ProcessResourceInventory: Codable, Equatable, Sendable {
    public let capturedAt: Date
    public let logicalProcessorCount: Int
    public let owners: [ProcessResourceOwner]
    /// Unique PID union of all observed roots, including a detached host.
    public let processes: [ProcessResourceUsage]
    public let issues: [ProcessResourceIssue]
    /// Known subtotal only; inspect isComplete before presenting it as a complete total.
    public let knownTotal: ProcessResourceMetrics

    public var isComplete: Bool {
        issues.isEmpty
    }

    /// Shared backend metrics are deliberately absent from individual owner subtotals.
    public func knownMetrics(forOwnerID ownerID: String) throws -> ProcessResourceMetrics {
        guard owners.contains(where: { $0.id == ownerID }) else {
            throw ProcessSampleError.incompleteEvidence
        }
        return try ProcessResourceProjection.sum(processes.filter { $0.ownerIDs == [ownerID] })
    }

    /// A backend shared within this project counts once; sharing across projects stays separate.
    public func knownMetrics(forProjectID projectID: String) throws -> ProcessResourceMetrics {
        let ownerIDs = Set(owners.filter { $0.projectID == projectID }.map(\.id))
        guard !ownerIDs.isEmpty else { throw ProcessSampleError.incompleteEvidence }
        return try ProcessResourceProjection.sum(processes.filter {
            !$0.ownerIDs.isEmpty && Set($0.ownerIDs).isSubset(of: ownerIDs)
        })
    }
}
