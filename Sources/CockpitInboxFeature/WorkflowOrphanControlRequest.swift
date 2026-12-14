import CoreDomain
import CryptoKit
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// Reversibly archives or restores tasks whose session tile is closed or deleted (finding #24).
/// Only the saved projection changes; native Goals, history and acceptance stay untouched.
/// `close_stalled` names delegations instead of tasks: each one listed in `stalled_delegations` without a
/// result ends with the caller's reason (#75), on the same durable request and receipt.
public struct WorkflowOrphanControlRequest: WorkflowControlIntent, Identifiable {
    public enum Action: String, Codable, Sendable {
        case archiveOrphaned = "archive_orphaned"
        case unarchive
        case closeStalled = "close_stalled"
    }

    public static let currentVersion = 1
    public static let inboxPrefix = "workflow-orphan-control-"
    public static let maximumTasks = 1000
    public let version: Int
    public let id: String
    public let action: Action
    public let caller: OrchestratorMessageCaller
    public let callerHints: SessionInsightHints
    public let projectID: String
    /// Empty: every task of the project in the matching state (batch per project). `close_stalled`: the
    /// delegation IDs, never empty, since closing ends each one for good.
    public let taskIDs: [String]
    public let reason: String
    /// External callers only: HMAC of `controlBinding` under the caller's control token.
    public let controlProof: String?

    /// What an external caller's proof is bound to; the request ID is a fresh UUID per intent.
    public var controlBinding: ControlBinding {
        Self.binding(id: id, action: action, projectID: projectID, taskIDs: taskIDs, reason: reason)
    }

    public init(
        id: String, action: Action, caller: OrchestratorMessageCaller, callerHints: SessionInsightHints,
        projectID: String, taskIDs: [String], reason: String, controlToken: String? = nil,
    ) throws {
        guard let tasks = Self.targets(taskIDs, action: action), let request = UUID(uuidString: id),
              let project = UUID(uuidString: projectID), Set(tasks).count == tasks.count,
              tasks.count <= Self.maximumTasks, Self.validText(reason), UUID(uuidString: caller.accountID) != nil,
              !caller.threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              caller.cwd.hasPrefix("/"), caller.isManaged || Self.externalAgent(caller) != nil else {
            throw WorkflowTaskControlError.invalid("request")
        }
        version = Self.currentVersion
        self.id = request.uuidString.lowercased(); self.action = action; self.caller = caller
        self.callerHints = callerHints; self.projectID = project.uuidString.lowercased()
        self.taskIDs = tasks.sorted(); self.reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let binding = Self.binding(
            id: self.id, action: action, projectID: self.projectID, taskIDs: self.taskIDs, reason: self.reason,
        )
        controlProof = caller.isManaged ? nil : controlToken.map { ControlProof.make(token: $0, binding: binding) }
    }

    /// `close_stalled` cannot be undone: its proof also binds the named delegations and the reason.
    private static func binding(
        id: String, action: Action, projectID: String, taskIDs: [String], reason: String,
    ) -> ControlBinding {
        switch action {
        case .archiveOrphaned: return .init(requestID: id, kind: .workflowOrphanArchive, target: projectID)
        case .unarchive: return .init(requestID: id, kind: .workflowOrphanUnarchive, target: projectID)
        case .closeStalled:
            let payload = (try? JSONEncoder().encode([taskIDs, [reason]])) ?? Data()
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            return .init(requestID: id, kind: .delegationStallClose, target: "\(projectID):\(digest)")
        }
    }

    /// Canonical task UUIDs, or for `close_stalled` canonical delegation IDs (at least one); nil when any
    /// ID is neither.
    private static func targets(_ ids: [String], action: Action) -> [String]? {
        let canonical = action == .closeStalled
            ? ids.map { $0.lowercased() }.filter(ExternalDelegationReceipt.isValidID)
            : ids.compactMap(UUID.init(uuidString:)).map { $0.uuidString.lowercased() }
        guard canonical.count == ids.count, action != .closeStalled || !canonical.isEmpty else { return nil }
        return canonical
    }

    public func hasSameIntent(as other: Self) -> Bool {
        version == other.version && id == other.id && action == other.action && caller == other.caller
            && projectID == other.projectID && taskIDs == other.taskIDs && reason == other.reason
    }

    /// A tile may act only in its own project; an external operator needs the user's control setting.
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
                  source.workingDirectory == caller.cwd,
                  source.projectID.lowercased() == projectID else { throw WorkflowTaskControlError.unauthorized }
        } else {
            guard let token = SessionControlAuthority.controlToken(explicit: controlToken), let controlProof,
                  ControlProof.verify(controlProof, token: token, binding: controlBinding) else {
                throw SessionControlRefusal.controlTokenRequired
            }
            guard let agent = Self.externalAgent(caller),
                  try SessionControlAuthority.resolve(
                      externalAgentID: agent, hints: callerHints, snapshot: snapshot, controlToken: controlToken,
                  ) == .externalOperator(agentID: agent) else { throw WorkflowTaskControlError.unauthorized }
        }
    }

    public func validate() throws {
        guard version == Self.currentVersion, try hasSameIntent(as: Self(
            id: id, action: action, caller: caller, callerHints: callerHints, projectID: projectID,
            taskIDs: taskIDs, reason: reason,
        )) else { throw WorkflowTaskControlError.invalid("request") }
    }

    private static func externalAgent(_ caller: OrchestratorMessageCaller) -> String? {
        guard caller.sessionID.hasPrefix(OrchestratorMessageCaller.externalPrefix) else { return nil }
        let agent = String(caller.sessionID.dropFirst(OrchestratorMessageCaller.externalPrefix.count))
        return ExternalDelegationReceipt.isValidAgentID(agent) ? agent : nil
    }

    private static func validText(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 1000 && !value.contains("\0")
    }
}
