import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// External notes have a declared origin, never a borrowed managed-session identity.
/// Reuses the durable receipt and guarded native input journal, preserving peer provenance.
public struct ExternalSessionNote: Codable, Equatable, Sendable {
    public static let prefix = "External coordination note v1\n"
    public let targetSessionID: String
    public let targetThreadID: String
    public let text: String
    /// An existing parent/worker relationship: a managed tile's, or the delegation an external agent created.
    public let delegationID: String?
    /// Exact native Goal identity for a managed owner handback. It is an admission binding, never approval.
    public let targetGoalCreatedAt: Int64?
    /// Explicit purpose; legacy and ordinary peer information never gain resume authority.
    public let resumeOriginalGoal: Bool?
    /// Explicit current project-lead information binding, never delegation or user authority.
    public let targetProjectID: String?
    public let targetLeadBindingID: String?
    /// True only when the address was the lead binding alone: the helper resolved `targetThreadID` from
    /// it, so delivery follows a thread change of the same bound lead (TC#231). An explicitly named
    /// `target_thread_id` keeps the exact thread, with or without the lead pair.
    public let followsLeadThread: Bool?
    /// Optional HMAC-SHA256 binding an orchestrator note to the user's control token (TC#206).
    public let controlProof: String?

    public init(
        targetSessionID: String, targetThreadID: String, text: String, delegationID: String? = nil,
        targetGoalCreatedAt: Int64? = nil, resumeOriginalGoal: Bool? = nil, targetProjectID: String? = nil,
        targetLeadBindingID: String? = nil, followsLeadThread: Bool? = nil, controlProof: String? = nil,
    ) throws {
        guard let target = UUID(uuidString: targetSessionID), Self.isValidProviderThreadID(targetThreadID) else {
            throw OrchestratorMessageError.invalid("target")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= SessionNoteRules.maximumLength else {
            throw OrchestratorMessageError.invalid("text")
        }
        self.targetSessionID = target.uuidString.lowercased()
        self.targetThreadID = targetThreadID
        self.text = text
        if let delegationID, !ExternalDelegationReceipt.isValidID(delegationID) {
            throw OrchestratorMessageError.invalid("delegation_id")
        }
        if let targetGoalCreatedAt, delegationID == nil || targetGoalCreatedAt <= 0 {
            throw OrchestratorMessageError.invalid("target_goal_created_at")
        }
        if resumeOriginalGoal != nil, delegationID == nil || targetGoalCreatedAt == nil {
            throw OrchestratorMessageError.invalid("resume_original_goal")
        }
        if targetProjectID != nil || targetLeadBindingID != nil {
            guard let project = targetProjectID.flatMap(UUID.init(uuidString:)),
                  let lead = targetLeadBindingID.flatMap(UUID.init(uuidString:)),
                  delegationID == nil, targetGoalCreatedAt == nil else {
                throw OrchestratorMessageError.invalid("project_lead")
            }
            self.targetProjectID = project.uuidString.lowercased()
            self.targetLeadBindingID = lead.uuidString.lowercased()
        } else {
            self.targetProjectID = nil
            self.targetLeadBindingID = nil
        }
        guard followsLeadThread != false, followsLeadThread == nil || self.targetLeadBindingID != nil else {
            throw OrchestratorMessageError.invalid("project_lead")
        }
        guard controlProof.map(ControlProof.isWellFormed) != false else {
            throw OrchestratorMessageError.invalid("control_proof")
        }
        self.followsLeadThread = followsLeadThread; self.controlProof = controlProof
        self.delegationID = delegationID; self.targetGoalCreatedAt = targetGoalCreatedAt
        self.resumeOriginalGoal = resumeOriginalGoal
    }

    public func request(id: String, caller: OrchestratorMessageCaller) throws -> OrchestratorMessageRequest {
        // An external agent may name only a delegation it created (checked against its receipt).
        let sourceValid = caller.isManaged ? delegationID != nil && controlProof == nil
            : targetGoalCreatedAt == nil && caller.externalAgentID != nil
        guard sourceValid, !caller.isManaged || targetLeadBindingID == nil,
              UUID(uuidString: caller.accountID) != nil, Self.isValidProviderThreadID(caller.threadID) else {
            throw OrchestratorMessageError.invalid("source")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let payload = try String(data: encoder.encode(self), encoding: .utf8) else {
            throw OrchestratorMessageError.invalid("text")
        }
        let message = Self.prefix + payload
        return try OrchestratorMessageRequest(id: id, caller: caller, message: message)
    }

    public static func decode(_ request: OrchestratorMessageRequest) throws -> Self {
        guard request.message.hasPrefix(prefix) else { throw OrchestratorMessageError.invalid("note") }
        let note = try JSONDecoder().decode(Self.self, from: Data(request.message.dropFirst(prefix.count).utf8))
        let validated = try Self(
            targetSessionID: note.targetSessionID, targetThreadID: note.targetThreadID, text: note.text,
            delegationID: note.delegationID, targetGoalCreatedAt: note.targetGoalCreatedAt,
            resumeOriginalGoal: note.resumeOriginalGoal, targetProjectID: note.targetProjectID,
            targetLeadBindingID: note.targetLeadBindingID, followsLeadThread: note.followsLeadThread,
            controlProof: note.controlProof,
        )
        guard try validated.request(id: request.id, caller: request.caller) == request else {
            throw OrchestratorMessageError.invalid("note")
        }
        return validated
    }

    /// The agent's words quoted inside a `cockpit-relay` block, with its rule, TC#286 role notice and
    /// optional verified TC#206 orchestrator header (`representsUser`). `marked: false` preserves earlier bindings.
    public func information(
        _ request: OrchestratorMessageRequest, fenceID: String? = nil, marked: Bool = true,
        representsUser: Bool = false, decisionLog: URL? = nil,
    ) -> String {
        header(request, marked: marked, user: representsUser, log: decisionLog)
            + " " + CockpitRelayFence.shortRule + "\n"
            + (marked ? roleNotice(request) ?? "" : "")
            + CockpitRelayFence.wrap(quotedText, source: .peer, seed: request.id, id: fenceID)
    }

    /// The text before the `cockpit-relay` block, for a note admitted by an earlier build that still
    /// waits. Remove after the first installed release that contains this code.
    public func legacyInformation(_ request: OrchestratorMessageRequest) -> String {
        header(request, marked: false, user: false, log: nil) + "\n" + quotedText
    }

    /// No notice for a declared ID of TC#206: its role is the one the rules give that ID.
    private func roleNotice(_ request: OrchestratorMessageRequest) -> String? {
        let caller = request.caller
        if let agent = caller.externalAgentID, SessionNoteRoleClaim.orchestratorAgentIDs.contains(agent) {
            return nil
        }
        let sender = caller.isManaged ? "Elternsession \(caller.sessionID)" : "erklärte Kennung \(caller.sessionID)"
        return SessionNoteRoleClaim.notice(in: text, sender: sender)
    }

    private var quotedText: String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
    }

    private func header(_ request: OrchestratorMessageRequest, marked: Bool, user: Bool, log: URL?) -> String {
        let caller = request.caller
        if user, marked, let agent = caller.externalAgentID, let representative = ProjectDecisionLog
            .header(agentID: agent, request: request, delegationID: delegationID, log: log) {
            return representative
        }
        let origin = caller.isManaged
            ? "Verwaltete Elternsession \(caller.sessionID), Delegation \(delegationID ?? "unbekannt")"
            : "Externer Agent (erklärte Identität) \(caller.sessionID)"
            + (marked ? ", " + SessionNoteRoleClaim.standing(ofExternalAgent: caller.externalAgentID) : "")
            + (delegationID.map { ", eigene Delegation \($0)" } ?? "")
        return origin + ", Thread \(request.caller.threadID). "
            + "Notiz \(request.id); keine neue Nutzerfreigabe, kein neues Goal."
    }

    public static let nativeBlocker = "NATIVE_PEER_INFORMATION_CHANNEL_UNAVAILABLE: "
        + "Originalsession bleibt erhalten; kein Nutzerinput, Start, Resume oder Goalwrite begonnen."

    public static let claudeCoordinatorAccountMissing = "ORCHESTRATOR_CLAUDE_ACCOUNT_MISSING: Für den "
        + "Claude-Koordinator ist kein Claude-Konto gewählt (Cockpit: Orchestrierungseinstellungen → Claude-Konto). "
        + "Eine Information an einen Projektlead braucht keinen Koordinator: cockpit_note mit target_project_id "
        + "und target_lead_binding_id aus cockpit_sessions."

    /// `claudeAccountMissing`: the coordinator runs on Claude Code without a chosen subscription
    /// account. Fail before the claim instead of letting the coordinator turn fail later.
    public static func orchestratorBlocker(
        enabled: Bool, workAllowed: Bool, account: String?, thread: String?, claudeAccountMissing: Bool = false,
    ) -> String? {
        if !enabled {
            return "ORCHESTRATOR_DISABLED"
        }
        if !workAllowed {
            return "ORCHESTRATOR_WORK_HELD"
        }
        if claudeAccountMissing {
            return claudeCoordinatorAccountMissing
        }
        if account == nil {
            return "ORCHESTRATOR_ACCOUNT_UNAVAILABLE"
        }
        if thread?.isEmpty != false {
            return "ORCHESTRATOR_THREAD_NOT_LOADED"
        }
        return nil
    }
}

/// Constructed only by AppShell from its current WorkerLink, never decoded from note bytes.
/// This snapshot is a consistency check; AppShell must renew the link/contract at every write boundary.
public struct SessionNoteDelegationBinding: Equatable, Sendable {
    public let delegationID: String
    public let source: SessionInsightEntry
    public let target: SessionInsightEntry

    public init(delegationID: String, source: SessionInsightEntry, target: SessionInsightEntry) {
        self.delegationID = delegationID; self.source = source; self.target = target
    }

    func confirms(caller: OrchestratorMessageCaller, entries: [SessionInsightEntry]) -> Bool {
        guard caller.isManaged, source.id.lowercased() == caller.sessionID,
              source.nativeThreadID == caller.threadID,
              source.accountID?.lowercased() == caller.accountID,
              SessionInsightCaller.standardized(source.workingDirectory)
              == SessionInsightCaller.standardized(caller.cwd) else { return false }
        // AppShell constructs this snapshot only after verifying the actual delegation launch.
        // Its selected worker account need not equal the parent's account.
        return entries.contains(where: { Self.sameBinding($0, source) })
            && entries.contains(where: { Self.sameBinding($0, target) })
    }

    private static func sameBinding(_ current: SessionInsightEntry, _ expected: SessionInsightEntry) -> Bool {
        current.id == expected.id && current.projectID == expected.projectID
            && current.accountID == expected.accountID && current.nativeThreadID == expected.nativeThreadID
            && current.workingDirectory == expected.workingDirectory && current.provider == expected.provider
            && current.model == expected.model && current.goal == expected.goal
    }
}

/// The app's side of `cockpit_note` once a note is checked: the throttle per sender, the notes
/// waiting for their target and at most one refusal notice per sender and throttle window, so a
/// refused sender does not get a new turn for every note. The inbox receipt stays durable until
/// this desk records a terminal outcome, so a restart can safely retry admission and delivery.
public struct SessionNoteDesk: Sendable {
    /// A note its target has not taken this long after intake is dropped; its moment has passed.
    public static let deliveryWindow: TimeInterval = 30 * 60

    public struct Pending: Equatable, Sendable {
        public let id: String
        public let admitted: SessionNoteRules.Admitted
        /// The text the target gets, with sender and the note's standing (`SessionNoteRules.message`).
        public let message: String
        public let expiresAt: Date
        /// Present only for notes received through the durable inbox.
        public let receipt: PendingSessionNote?
    }

    public enum Decision: Equatable, Sendable {
        case accepted(Pending)
        /// `tell`: the sender to tell why; nil when it is unknown, the note merely expired, or the
        /// sender heard of a refusal within the throttle window.
        case refused(id: String, SessionNoteRefusal, tell: SessionInsightEntry?)
    }

    public private(set) var pending: [Pending] = []
    private var throttle: SessionNoteThrottle
    private var toldAt: [String: Date] = [:]

    public init(throttle: SessionNoteThrottle = .init()) {
        self.throttle = throttle
    }

    /// `refusing` adds the app's own rules for an admitted note (e.g. a chat's outward steps).
    public mutating func take(
        _ checks: [SessionNoteCheck], now: Date = Date(),
        refusing: (SessionNoteRules.Admitted) -> SessionNoteRefusal? = { _ in nil },
    ) -> [Decision] {
        checks.compactMap { check in
            switch check.result {
            case let .failure(refusal):
                return refuse(check, refusal, now: now)
            case let .success(admitted):
                if let refusal = refusing(admitted) {
                    return refuse(check, refusal, now: now)
                }
                guard !pending.contains(where: { $0.id == check.request.id }) else { return nil }
                guard throttle.admits(admitted.sender.id, to: admitted.target.id, now: now) else {
                    return refuse(check, .tooMany, now: now)
                }
                let note = Pending(
                    id: check.request.id, admitted: admitted, message: SessionNoteRules.message(admitted),
                    expiresAt: now.addingTimeInterval(Self.deliveryWindow), receipt: check.receipt,
                )
                pending.append(note)
                return .accepted(note)
            }
        }
    }

    /// Takes the notes past their window out and returns them.
    public mutating func expire(now: Date = Date()) -> [Pending] {
        let expired = pending.filter { $0.expiresAt <= now }
        pending.removeAll { $0.expiresAt <= now }
        return expired
    }

    /// A note its target took, or that has nowhere to go any more.
    public mutating func finish(_ id: String, receipt: PendingSessionNote? = nil) {
        pending.removeAll { $0.id == id && (receipt == nil || $0.receipt == receipt) }
    }

    private mutating func refuse(_ check: SessionNoteCheck, _ refusal: SessionNoteRefusal, now: Date) -> Decision {
        let id = check.request.id
        guard refusal != .expired, let sender = check.sender,
              now.timeIntervalSince(toldAt[sender.id] ?? .distantPast) >= throttle.window
        else { return .refused(id: id, refusal, tell: nil) }
        toldAt[sender.id] = now
        return .refused(id: id, refusal, tell: sender)
    }
}
