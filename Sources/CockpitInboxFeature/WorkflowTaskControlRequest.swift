import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// Archives a saved workflow projection only. This request never authorizes a native Goal write.
public struct WorkflowTaskControlRequest: WorkflowControlIntent, Identifiable {
    public static let currentVersion = 1
    public static let inboxPrefix = "workflow-task-control-"
    public let version: Int
    public let id: String
    public let caller: OrchestratorMessageCaller
    public let callerHints: SessionInsightHints
    public let taskID: String
    public let projectID: String
    public let sessionID: String
    public let accountID: String
    public let threadID: String
    public let expectedContractRevision: String
    public let expectedSourceRevision: String?
    public let expectedGoalCreatedAt: Int64
    public let expectedGoalObjective: String
    public let reason: String
    /// External callers only: HMAC of `controlBinding` under the caller's control token.
    public let controlProof: String?

    /// What an external caller's proof is bound to; the request ID is a fresh UUID per intent.
    public var controlBinding: ControlBinding {
        .init(requestID: id, kind: .workflowTaskArchive, target: taskID)
    }

    public init(
        id: String, caller: OrchestratorMessageCaller, callerHints: SessionInsightHints,
        target: WorkflowTaskInsightEntry, projectID: String, reason: String, controlToken: String? = nil,
    ) throws {
        guard let request = UUID(uuidString: id), let task = UUID(uuidString: target.id),
              let project = UUID(uuidString: projectID), let session = target.sessionID.flatMap(UUID.init(uuidString:)),
              let account = target.accountID.flatMap(UUID.init(uuidString:)),
              let thread = target.threadID, Self.validText(thread, limit: 1024),
              target.origin == "nativeGoal", let createdAt = target.nativeGoalCreatedAt, createdAt > 0,
              Self.validText(target.objective, limit: 65536),
              Self.validText(target.contractRevision, limit: 1024),
              target.sourceRevision.map({ Self.validText($0, limit: 4096) }) ?? true,
              target.projectIDs.contains(project.uuidString.lowercased()), target.archivedAt == nil,
              Self.validText(reason, limit: 4000), reason.count <= 1000,
              UUID(uuidString: caller.accountID) != nil, Self.validText(caller.threadID, limit: 1024),
              caller.cwd.hasPrefix("/"), Self.validText(caller.cwd, limit: 16384),
              caller.isManaged || Self.externalAgent(caller) != nil else {
            throw WorkflowTaskControlError.invalid("request")
        }
        version = Self.currentVersion
        self.id = request.uuidString.lowercased(); self.caller = caller; self.callerHints = callerHints
        taskID = task.uuidString.lowercased(); self.projectID = project.uuidString.lowercased()
        sessionID = session.uuidString.lowercased(); accountID = account.uuidString.lowercased(); threadID = thread
        expectedContractRevision = target.contractRevision; expectedSourceRevision = target.sourceRevision
        expectedGoalCreatedAt = createdAt; expectedGoalObjective = target.objective; self.reason = reason
        let binding = ControlBinding(requestID: self.id, kind: .workflowTaskArchive, target: taskID)
        controlProof = caller.isManaged ? nil : controlToken.map { ControlProof.make(token: $0, binding: binding) }
    }

    /// Process ancestry changes between retries; original native identity and the payload do not.
    public func hasSameIntent(as other: Self) -> Bool {
        version == other.version && id == other.id && caller == other.caller
            && taskID == other.taskID && projectID == other.projectID && sessionID == other.sessionID
            && accountID == other.accountID && threadID == other.threadID
            && expectedContractRevision == other.expectedContractRevision
            && expectedSourceRevision == other.expectedSourceRevision
            && expectedGoalCreatedAt == other.expectedGoalCreatedAt
            && expectedGoalObjective == other.expectedGoalObjective && reason == other.reason
    }

    /// Called again by the live consumer, including immediately before the persistence effect.
    /// `controlToken`: the token this process holds (helper: tool field or environment; app: its
    /// keychain). An external request must carry a proof the helper made from the caller's token for
    /// exactly this request; the app checks it with its own copy, so a hand-written file or a rotated
    /// token archives nothing (as `CockpitControlGate`; review of f6ed64ff4, 12.11.2026).
    public func authorize(in snapshot: SessionInsightSnapshot, controlToken: String? = nil) throws {
        guard version == Self.currentVersion, snapshot.freshness() == .current else {
            throw WorkflowTaskControlError.invalid("version_or_snapshot")
        }
        if caller.isManaged {
            guard let source = snapshot.sessions.first(where: { $0.id.lowercased() == caller.sessionID }),
                  source.accountID?.lowercased() == caller.accountID, source.nativeThreadID == caller.threadID,
                  source.workingDirectory == caller.cwd, source.projectID.lowercased() == projectID,
                  sessionID == caller.sessionID else { throw WorkflowTaskControlError.unauthorized }
        } else {
            guard let token = SessionControlAuthority.controlToken(explicit: controlToken), let controlProof,
                  ControlProof.verify(controlProof, token: token, binding: controlBinding) else {
                throw SessionControlRefusal.controlTokenRequired
            }
            guard let agent = Self.externalAgent(caller),
                  try SessionControlAuthority.resolve(
                      externalAgentID: agent, hints: callerHints, snapshot: snapshot, controlToken: controlToken,
                  ) == .externalOperator(agentID: agent),
                  SessionInsightScope.projectID(
                      caller: nil, workingDirectory: caller.cwd, entries: snapshot.sessions,
                  )?.lowercased() == projectID else { throw WorkflowTaskControlError.unauthorized }
        }
    }

    /// Validate decoded envelopes too; Codable must not bypass constructor boundary validation.
    public func validate() throws {
        var target = WorkflowTaskInsightEntry(
            id: taskID, projectIDs: [projectID], origin: "nativeGoal", objective: expectedGoalObjective,
            sourceReference: "", contractRevision: expectedContractRevision, phase: "acceptance", criteria: [],
            packageStatuses: [], snapshotCapturedAt: .distantPast, snapshotIsFresh: false,
        )
        target.sourceRevision = expectedSourceRevision; target.nativeGoalCreatedAt = expectedGoalCreatedAt
        target.sessionID = sessionID; target.accountID = accountID; target.threadID = threadID
        guard version == Self.currentVersion, try hasSameIntent(as: Self(
            id: id, caller: caller, callerHints: callerHints, target: target, projectID: projectID, reason: reason,
        )) else { throw WorkflowTaskControlError.invalid("request") }
    }

    private static func externalAgent(_ caller: OrchestratorMessageCaller) -> String? {
        guard caller.sessionID.hasPrefix(OrchestratorMessageCaller.externalPrefix) else { return nil }
        let agent = String(caller.sessionID.dropFirst(OrchestratorMessageCaller.externalPrefix.count))
        return ExternalDelegationReceipt.isValidAgentID(agent) ? agent : nil
    }

    private static func validText(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= limit
            && !value.contains("\0")
    }
}

public enum WorkflowTaskControlError: LocalizedError, Equatable {
    case invalid(String), unauthorized, stale, conflict, notFound, busy

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: " + field
        case .unauthorized: "SOURCE_UNAUTHORIZED: original caller, project and control policy must still match."
        case .stale: "TASK_CHANGED: read the original task and native source again."
        case .conflict: "REQUEST_CONFLICT: request_id belongs to another intent or phase."
        case .notFound: "REQUEST_NOT_FOUND: no task-control receipt for this caller."
        case .busy: "REQUEST_BUSY: retry the same request_id without changing its intent."
        }
    }
}
