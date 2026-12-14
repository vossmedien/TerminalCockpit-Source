import Foundation

/// A direct exchange between the user and the coordinator, persisted with the orchestration state.
public struct OrchestrationChatMessage: Codable, Equatable, Identifiable, Sendable {
    /// Original intake stays in this message; a retry changes its assessment attempt, never its identity.
    public struct SessionStart: Codable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable {
            case admitting, queued, assessing, waiting, succeeded, failed, unknown
        }

        /// The user's own advanced choice; the background start uses it unchanged, without an assessment.
        public struct ManualSelection: Codable, Equatable, Sendable {
            public let model: String
            public let reasoning: String
            public let permissions: SessionPermissionConfiguration
            public let memory: MemoryPackConfiguration
            public let workingDirectory: String

            public init(
                model: String, reasoning: String, permissions: SessionPermissionConfiguration,
                memory: MemoryPackConfiguration, workingDirectory: String,
            ) {
                self.model = model
                self.reasoning = reasoning
                self.permissions = permissions
                self.memory = memory
                self.workingDirectory = workingDirectory
            }
        }

        public let projectID: ProjectID
        public let projectName: String
        public let projectPath: String
        public let provider: String?
        public let accountID: AccountID?
        /// A remote intake must retain its live device permit; persistence alone cannot restore it.
        public let requiresLiveCompanionAuthorization: Bool?
        /// Nil for task-first starts; set, `provider` and `accountID` are fixed too.
        public let manual: ManualSelection?
        /// Nil in intakes saved before plan starts existed, read as `automatic`.
        public let planStart: SessionPlanStart?
        /// Nil in intakes saved before native agent modes existed, read as `.standard`.
        public var agentMode: NativeAgentMode?
        /// Nil/false preserves interactive interview unless explicitly skipped (`[skip-interview]`).
        public var skipInterview: Bool?
        public var phase: Phase
        public var attemptID: UUID?
        public var detail: String?

        public init(
            projectID: ProjectID, projectName: String, projectPath: String,
            provider: String?, accountID: AccountID?, requiresLiveCompanionAuthorization: Bool = false,
            manual: ManualSelection? = nil, planStart: SessionPlanStart = .automatic,
            agentMode: NativeAgentMode? = nil, skipInterview: Bool? = nil,
        ) {
            self.projectID = projectID
            self.projectName = projectName
            self.projectPath = projectPath
            self.provider = provider
            self.accountID = accountID
            self.requiresLiveCompanionAuthorization = requiresLiveCompanionAuthorization ? true : nil
            self.manual = manual
            self.planStart = planStart == .automatic ? nil : planStart
            self.agentMode = agentMode == .standard ? nil : agentMode
            self.skipInterview = skipInterview == true ? true : nil
            phase = .admitting
        }

        public func matchesIntent(_ other: Self) -> Bool {
            projectID == other.projectID && projectName == other.projectName && projectPath == other.projectPath
                && provider == other.provider && accountID == other.accountID
                && (requiresLiveCompanionAuthorization ?? false)
                == (other.requiresLiveCompanionAuthorization ?? false) && manual == other.manual
                && planStart == other.planStart
                && effectiveAgentMode == other.effectiveAgentMode
                && effectiveSkipInterview == other.effectiveSkipInterview
        }

        public var effectivePlanStart: SessionPlanStart {
            planStart ?? .automatic
        }

        public var effectiveAgentMode: NativeAgentMode {
            agentMode ?? .standard
        }

        public var effectiveSkipInterview: Bool {
            skipInterview ?? false
        }
    }

    public enum Role: String, Codable, Sendable {
        case user
        case coordinator
    }

    public enum Outcome: String, Codable, Sendable { case answered, failed }

    public enum Provenance: String, Codable, Sendable { case externalAgentInformation }

    /// A bound request records its intake target; its reply records the actual native assessment thread.
    public struct NativeReplyBinding: Codable, Equatable, Sendable {
        public let accountID: AccountID
        public let requestThreadID: String?
        public let threadID: String

        public init(accountID: AccountID, requestThreadID: String?, threadID: String) {
            self.accountID = accountID
            self.requestThreadID = requestThreadID
            self.threadID = threadID
        }
    }

    /// History limit per conversation channel; pending durable receipts are retained separately.
    public static let maximumStoredMessages = 60
    public static let maximumTextLength = 4000

    public let id: UUID
    public let role: Role
    public let text: String
    public let createdAt: Date
    /// The timeline entry this message is about, so the answer shows up at that entry.
    public let inReplyTo: UUID?
    /// Something the Cockpit did (a delegation started, a result arrived), noted for the
    /// orchestrator's context; the conversation view shows it in the timeline, not as a message.
    public let isEvent: Bool?
    /// The session a message came from or went to when it did not happen in this chat, e.g. an
    /// "@orchestrator" request typed in a session and its answer.
    public let sessionOrigin: String?
    /// The tile that origin names; titles repeat (two "FillIt" tiles), the ID does not. Nil in
    /// messages saved before it existed.
    public let originSessionID: SessionID?
    /// Nil keeps older saved conversations readable; new failures are explicit, never inferred from text.
    public let outcome: Outcome?
    /// A note that the orchestrator's message or goal reached `originSessionID`: relayed over the
    /// tile's own channel, typed and confirmed. Nil for every other note (an answer to the session's
    /// request, a text held for approval), which says nothing of an arrival.
    public let reachedSession: Bool?
    /// Agent information and its reply retain their non-user authority across persisted history.
    public let provenance: Provenance?
    /// Nil in legacy/local messages; bound requests and their replies retain native target provenance.
    public let nativeReplyBinding: NativeReplyBinding?
    /// True only for a locally confirmed refusal before its native prompt was sent.
    public let preDispatchRejected: Bool?
    /// The message selected for a direct reply; quoted evidence never gains user authority.
    public let quotedMessage: OrchestrationChatQuote?
    /// Exact worker-report bytes behind this informational message; nil in older chat records.
    public let workerReportFileDigest: String?
    /// The immutable inbox basename; pending acknowledgements survive history truncation and clearing.
    public let workerReportFileName: String?
    public var workerReportAwaitingAcknowledgement: Bool?
    /// Nil retains legacy and ordinary chats. The message's ID/text are the request's exact identity/body.
    public var sessionStart: SessionStart?

    public var retainsSessionStart: Bool {
        sessionStart.map { $0.phase != .succeeded } ?? false
    }

    public init(
        id: UUID = UUID(), role: Role, text: String, createdAt: Date = Date(), inReplyTo: UUID? = nil,
        isEvent: Bool? = nil, sessionOrigin: String? = nil, outcome: Outcome? = nil,
        originSessionID: SessionID? = nil, reachedSession: Bool? = nil,
        provenance: Provenance? = nil, nativeReplyBinding: NativeReplyBinding? = nil,
        preDispatchRejected: Bool? = nil, quotedMessage: OrchestrationChatQuote? = nil,
        preservesValidatedRequest: Bool = false,
        workerReportFileDigest: String? = nil,
        workerReportFileName: String? = nil, workerReportAwaitingAcknowledgement: Bool? = nil,
        sessionStart: SessionStart? = nil,
    ) {
        self.id = id
        self.role = role
        // A cut never leaves a relayed block open (`CockpitRelayFence`).
        self.text = preservesValidatedRequest ? text
            : CockpitRelayFence.fittingPrefix(text, maxCharacters: Self.maximumTextLength)
        self.createdAt = createdAt
        self.inReplyTo = inReplyTo
        self.isEvent = isEvent
        self.sessionOrigin = sessionOrigin
        self.originSessionID = originSessionID
        self.outcome = outcome
        self.reachedSession = reachedSession
        self.provenance = provenance
        self.nativeReplyBinding = nativeReplyBinding
        self.preDispatchRejected = preDispatchRejected == true ? true : nil
        self.quotedMessage = quotedMessage
        self.workerReportFileDigest = workerReportFileDigest
        self.workerReportFileName = workerReportFileName
        self.workerReportAwaitingAcknowledgement = workerReportAwaitingAcknowledgement
        self.sessionStart = sessionStart
    }

    /// Watchdog lines saved before 31.10.2026 count as events too: their history stays, they stop
    /// reading as failed messages and leave the iPhone's conversation.
    public var isCockpitEvent: Bool {
        isEvent == true || isDeliveryWatchdogLine || isCockpitNoticeLine
    }
}
