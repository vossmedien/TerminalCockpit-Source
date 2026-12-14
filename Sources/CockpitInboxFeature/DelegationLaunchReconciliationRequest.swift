import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// A new observation request for an existing launch. It never authorizes another launch or input.
public struct DelegationLaunchReconciliationRequest: Codable, Equatable, Sendable {
    public enum Purpose: String, Codable, Sendable { case acceptedLegacyReport = "accepted_legacy_report" }
    public let id: String
    public let originalDelegationID: String
    public let caller: OrchestratorMessageCaller
    public let externalAgentID: String?
    public let createdAt: Date
    public let purpose: Purpose?
    public let legacyReport: LegacyReportRecoveryExpectation?

    public var isLegacyReportRecovery: Bool {
        purpose == .acceptedLegacyReport
    }

    public init(
        id: String, originalDelegationID: String, caller: OrchestratorMessageCaller, createdAt: Date = Date(),
        externalAgentID: String? = nil, purpose: Purpose? = nil, legacyReport: LegacyReportRecoveryExpectation? = nil,
    ) throws {
        guard let uuid = UUID(uuidString: id) else {
            throw DelegationLaunchReconciliationError.invalid("request_id")
        }
        guard originalDelegationID.utf8.count == 8,
              originalDelegationID.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else {
            throw DelegationLaunchReconciliationError.invalid("original_delegation_id")
        }
        let external = externalAgentID.map {
            ExternalDelegationReceipt.isValidAgentID($0)
                && caller.sessionID == (OrchestratorMessageCaller.externalPrefix + $0).lowercased()
        } ?? false
        guard (caller.isManaged && externalAgentID == nil
            && UUID(uuidString: caller.accountID) != nil && !caller.threadID.isEmpty) || external,
            caller.threadID.utf8.count <= 1024,
            caller.cwd.hasPrefix("/"), caller.cwd.utf8.count <= 4096,
            !caller.threadID.contains(where: { $0.isNewline || $0 == "\0" }),
            !caller.cwd.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw DelegationLaunchReconciliationError.invalid("original_caller")
        }
        self.id = uuid.uuidString.lowercased()
        self.originalDelegationID = originalDelegationID
        self.caller = caller
        self.externalAgentID = externalAgentID
        self.createdAt = createdAt
        self.purpose = purpose; self.legacyReport = legacyReport
        if purpose == .acceptedLegacyReport {
            guard external, UUID(uuidString: caller.accountID) != nil, !caller.threadID.isEmpty,
                  let legacyReport else { throw DelegationLaunchReconciliationError.invalid("legacy_operator") }
            try legacyReport.validate()
        } else if legacyReport != nil {
            throw DelegationLaunchReconciliationError.invalid("purpose")
        }
    }

    public var intentID: String {
        "worker-handoff:" + originalDelegationID
    }

    public func hasSameIntent(as other: Self) -> Bool {
        id == other.id && originalDelegationID == other.originalDelegationID
            && externalAgentID == other.externalAgentID && purpose == other.purpose
            && legacyReport == other.legacyReport && sameOriginalCaller(other.caller)
    }

    /// The legacy external contract recorded only a declared identity and CWD, not source account/thread.
    public func sameOriginalCaller(_ other: OrchestratorMessageCaller) -> Bool {
        caller.isManaged || isLegacyReportRecovery ? caller == other
            : !other.isManaged && caller.sessionID == other.sessionID && caller.cwd == other.cwd
    }

    public func matchesOriginalCaller(
        _ original: ExternalDelegationReceipt, launch: NativeInstructionReceipt,
    ) -> Bool {
        guard !isLegacyReportRecovery, original.id == originalDelegationID, original.workingDirectory == caller.cwd,
              let plan = launch.launchPlan, plan.handoffID == intentID else { return false }
        if caller.isManaged {
            return original.externalAgentID.isEmpty
                && plan.parentSessionID?.rawValue.uuidString.lowercased() == caller.sessionID
                && plan.parentAccountID?.rawValue.uuidString.lowercased() == caller.accountID
                && plan.parentThreadID == caller.threadID
        }
        return plan.parentSessionID == nil
            && !original.externalAgentID.isEmpty && original.externalAgentID == externalAgentID
    }
}

public enum DelegationLaunchReconciliationPhase: String, Codable, Sendable {
    case queued, checking, bound, unresolved, refused, reportRecovered
}

/// `bound` proves only the existing launch binding; input acceptance and Goal remain separate receipts.
public struct DelegationLaunchReconciliationReceipt: Codable, Equatable, Sendable {
    public let request: DelegationLaunchReconciliationRequest
    public var phase: DelegationLaunchReconciliationPhase
    public var updatedAt: Date
    public var detail: String?
    public var launchReceiptID: UUID?
    public var sessionID: String?
    public var threadID: String?
    public var runtimeIdentifier: String?
    public var processID: Int32?
    public var processStartedAt: Date?
    public var backendProcessID: Int32?
    public var backendProcessStartedAt: Date?
    /// A durable hold, never permission to replay the initial brief or change the original Goal.
    public var originalRestoreClaim: DelegationLaunchRestoreClaim?
    public var recoveredReportDigest: String?
}

public struct DelegationLaunchRestoreClaim: Codable, Equatable, Sendable {
    public let request: DelegationLaunchReconciliationRequest
    public let launchReceiptID: UUID
    public let launchRevision: Int
    public let target: NativeInstructionTarget
    public let contractDigest: String
    public let payloadDigest: String
    public let bindingDigest: String

    public init(
        request: DelegationLaunchReconciliationRequest, launch: NativeInstructionReceipt, bindingDigest: String,
    ) throws {
        _ = try DelegationLaunchReconciliationRequest(
            id: request.id, originalDelegationID: request.originalDelegationID, caller: request.caller,
            externalAgentID: request.externalAgentID,
        )
        guard !request.isLegacyReportRecovery, launch.intentID == request.intentID, launch.phase == .waiting,
              [.unknown, .bound].contains(launch.launchState), launch.revision >= 0,
              launch.authorizationScope == "worker-handoff", launch.authorizationID == launch.intentID,
              let plan = launch.launchPlan, plan.handoffID == launch.intentID,
              [bindingDigest, plan.contractDigest, launch.payloadDigest].allSatisfy({
                  $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) }
              }) else { throw DelegationLaunchReconciliationError.conflict }
        self.request = request; launchReceiptID = launch.receiptID; launchRevision = launch.revision
        target = launch.target; contractDigest = plan.contractDigest; payloadDigest = launch.payloadDigest
        self.bindingDigest = bindingDigest
    }

    public func matches(_ launch: NativeInstructionReceipt) -> Bool {
        launch.receiptID == launchReceiptID && launch.intentID == request.intentID && launch.target == target
            && launch.payloadDigest == payloadDigest && launch.launchPlan?.contractDigest == contractDigest
            && launch.authorizationScope == "worker-handoff" && launch.authorizationID == launch.intentID
            && launch.revision >= launchRevision
    }
}

public enum DelegationLaunchReconciliationError: LocalizedError, Equatable {
    case invalid(String), conflict, notFound, busy, sourceUnavailable

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: \(field)"
        case .conflict: "RECONCILE_REQUEST_CONFLICT: request_id gehört zu einem anderen Originalversuch oder Zustand."
        case .notFound: "RECONCILE_REQUEST_NOT_FOUND: Keine Quittung für diesen Originalcaller."
        case .busy: "RECONCILE_REQUEST_BUSY: Gleiche request_id beibehalten."
        case .sourceUnavailable:
            "RECONCILE_SOURCE_UNCONFIRMED: Aktuelle MCP-Session-, Account-, Thread- oder CWD-Bindung nicht bestätigt."
        }
    }
}
