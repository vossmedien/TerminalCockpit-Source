import Foundation

public enum OrchestrationMode: String, Codable, CaseIterable, Equatable, Sendable {
    case observe
    case suggest
    case steer
}

public struct OrchestrationSessionIdentity: Codable, Equatable, Hashable, Sendable {
    public let accountID: AccountID
    public let projectID: ProjectID
    public let sessionID: SessionID
    public let threadID: String?
    public let runtimeIdentifier: String

    public init(
        accountID: AccountID,
        projectID: ProjectID,
        sessionID: SessionID,
        threadID: String? = nil,
        runtimeIdentifier: String,
    ) {
        self.accountID = accountID
        self.projectID = projectID
        self.sessionID = sessionID
        self.threadID = threadID
        self.runtimeIdentifier = runtimeIdentifier
    }
}

public struct OrchestrationPolicy: Codable, Equatable, Sendable {
    public static let defaultMaximumDecisionEntries = 500
    public static let defaultMaximumSnapshotItems = 128

    public var text: String
    public var version: Int
    public var maximumDecisionEntries: Int
    public var maximumSnapshotItems: Int

    public init(
        text: String = "",
        version: Int = 0,
        maximumDecisionEntries: Int = Self.defaultMaximumDecisionEntries,
        maximumSnapshotItems: Int = Self.defaultMaximumSnapshotItems,
    ) {
        self.text = text
        self.version = version
        self.maximumDecisionEntries = maximumDecisionEntries
        self.maximumSnapshotItems = maximumSnapshotItems
    }
}

/// Native CLI that runs coordinator assessments. Missing values decode as Codex.
public enum OrchestrationCoordinatorProvider: String, Codable, CaseIterable, Equatable, Sendable {
    case codex
    case claudeCode
    /// The OpenCode CLI, free and Go-plan models alike (ADR 0039 revised 22.10.2026).
    case openCode
}

public struct OrchestrationModelSelection: Codable, Equatable, Sendable {
    public var model: String
    public var reasoningEffort: String?
    public var provider: OrchestrationCoordinatorProvider?

    public init(
        model: String, reasoningEffort: String? = nil, provider: OrchestrationCoordinatorProvider? = nil,
    ) {
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.provider = provider
    }

    public var effectiveProvider: OrchestrationCoordinatorProvider {
        provider ?? .codex
    }
}

public enum OrchestrationModelStrategyKind: String, Codable, CaseIterable, Equatable, Sendable {
    case fixed
    case automatic
}

public struct OrchestrationModelStrategy: Codable, Equatable, Sendable {
    public var kind: OrchestrationModelStrategyKind
    public var selection: OrchestrationModelSelection?

    public init(
        kind: OrchestrationModelStrategyKind = .fixed,
        selection: OrchestrationModelSelection? = nil,
    ) {
        self.kind = kind
        self.selection = selection
    }
}

public struct OrchestrationSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var mode: OrchestrationMode
    public var orchestratorAccountID: AccountID?
    public var orchestratorThreadID: String?
    public var orchestratorHistoryAccountID: AccountID?
    /// Native coordinator permissions; nil retains the historical read-only/never policy.
    public var coordinatorPermissions: SessionPermissionConfiguration?
    public var selectedSessions: [OrchestrationSessionIdentity]
    public var modelStrategy: OrchestrationModelStrategy
    public var policy: OrchestrationPolicy
    public var tokenBudget: Int?
    public var accountReserves: [OrchestrationAccountReserve]?
    public var automaticWorkMinimumRemainingPercent: Int?
    public var finishedWorkerCloseMinutes: Int?

    public var automaticWorkMinimum: Int {
        min(100, max(0, automaticWorkMinimumRemainingPercent ?? 10))
    }

    public var workerCloseDelay: TimeInterval {
        Double(min(1440, max(0, finishedWorkerCloseMinutes ?? 30))) * 60
    }

    /// Delegation proposals are delivered automatically within capacity; missing means enabled.
    public var autoDelegation: Bool?
    /// Legacy persisted worker cap, retained for decoding only. The user removed fixed caps.
    public var maximumConcurrentSubagents: Int?
    /// Explicit native project parents. Missing in older saved settings; direct input bypasses global assessment.
    public var projectLeads: [ProjectLeadBinding]?
    /// Permanent responsibilities; dormant entries have no native session or thread.
    public var projectLeadAssignments: [ProjectLeadAssignment]?

    /// Whether wrap-up requests for met goals or unproductive loops are delivered without review.
    public var autoCompletion: Bool?

    /// Whether the coordinator's own answers to session questions are delivered without review.
    public var autoAnswer: Bool?

    /// Set once every task was moved to automatic model choice; later user choices stay fixed.
    public var automaticModelChoiceAdopted: Bool?

    /// Set once a Claude strategy fixed on the former default moved to the register (TC#42); later
    /// fixed choices stay fixed.
    public var registerModelChoiceAdopted: Bool?

    /// Set once the tasks orphaned before this migration were archived reversibly (finding #24).
    public var orphanedTasksMigrated: Bool?

    /// The cheaper model for routine assessments; nil derives it from the configured one.
    public var routineModel: OrchestrationModelSelection?

    /// YOLO: yes/no questions are confirmed with yes instead of asking the user; missing means off.
    public var yolo: Bool?

    /// In YOLO mode, questions about money or credentials still reach the user; missing means on.
    public var yoloGuard: Bool?

    /// The model for a call: the configured one on escalation, otherwise the cheaper routine model.
    /// `catalog` lists the model IDs the Claude coordinator's login offers; it names the cheaper model.
    public func coordinatorModel(escalated: Bool, catalog: [String] = []) -> OrchestrationModelSelection? {
        guard !escalated, let configured = modelStrategy.selection else { return modelStrategy.selection }
        // A routine model left from another provider would route routine work to an account the
        // coordinator no longer uses (e.g. an exhausted Codex account after a switch to Claude).
        if let routineModel {
            // One left from another provider means the user's choice was not renewed after a
            // switch; the configured model is then the safe answer, never a silent downgrade.
            return routineModel.effectiveProvider == configured.effectiveProvider ? routineModel : configured
        }
        guard derivesRoutineModel else { return configured }
        return OrchestrationModelSelection(
            model: Self.routineClaudeModel(in: catalog), reasoningEffort: configured.reasoningEffort,
            provider: .claudeCode,
        )
    }

    /// Whether routine turns derive a cheaper model: no routine model chosen, Claude Opus configured.
    public var derivesRoutineModel: Bool {
        guard routineModel == nil, let configured = modelStrategy.selection else { return false }
        return configured.effectiveProvider == .claudeCode && configured.model.lowercased().contains("opus")
    }

    /// The catalog's Sonnet, its standard context first. Last resort when no catalog lists one:
    /// Claude Code's `sonnet` alias, which the CLI resolves to its current Sonnet, so no version
    /// is pinned here.
    static func routineClaudeModel(in catalog: [String]) -> String {
        let sonnets = catalog.filter { $0.lowercased().contains("sonnet") }
        return sonnets.first { !$0.hasSuffix("[1m]") } ?? sonnets.first ?? "sonnet"
    }

    public var answersQuestionsAutomatically: Bool {
        (autoAnswer ?? true) || confirmsYesNoAutomatically
    }

    /// The coordinator's answer to a session's question goes out by itself: always when steering,
    /// when suggesting only with automatic answers on. Observing answers nothing.
    public var coordinatorAnswersQuestions: Bool {
        mode == .steer || (mode == .suggest && answersQuestionsAutomatically)
    }

    public var confirmsYesNoAutomatically: Bool {
        yolo ?? false
    }

    public var yoloKeepsSensitiveQuestions: Bool {
        yoloGuard ?? true
    }

    public var deliversCompletionAutomatically: Bool {
        autoCompletion ?? true
    }

    public var delegatesAutomatically: Bool {
        autoDelegation ?? true
    }

    /// The user's operating mode (ADR 0057); missing means `everyday`, so older settings change nothing.
    public var spendingMode: SpendingMode?
    /// The one worker profile of the saving mode; nil means no cheap worker is confirmed.
    public var workerProfile: WorkerProfile?
    /// One-off user approval for a single more expensive run (D4).
    public var spendingEscalation: SpendingEscalationGrant?
    /// Per-project data class and user release (D2), keyed by the project's UUID string.
    public var projectDataClasses: [String: ProjectDataClassification]?

    /// The mode that applies; the saving mode is absent until the user switches it on.
    public var effectiveSpendingMode: SpendingMode {
        spendingMode ?? .everyday
    }

    /// The project's data class: the recorded entry wins, else the project's default (D2).
    public func dataClassification(
        projectID: String, name: String, path: String, groupName: String?,
    ) -> ProjectDataClassification {
        ProjectDataClassRule.classification(
            projectName: name, path: path, groupName: groupName,
            recorded: projectDataClasses?[projectID.lowercased()],
        )
    }

    /// A settings draft may add, replace or withdraw an approval that is still unused. A grant that is
    /// already reserved or spent stays exactly as stored, so an open sheet cannot revive it (W5).
    public func spendingEscalationInLine(with stored: OrchestrationSettings) -> SpendingEscalationGrant? {
        guard let current = stored.spendingEscalation, !current.isAvailable else { return spendingEscalation }
        return current
    }

    /// Reserves a free approval for one delegation and project at the planning check; a later effect
    /// check of the same delegation keeps it, and no parallel start can take it (D4).
    public mutating func reserveSpendingEscalation(delegation: String, projectID: String?, at date: Date = Date()) {
        guard var grant = spendingEscalation, grant.isAvailable else { return }
        grant.reserve(delegation: delegation, projectID: projectID, at: date)
        spendingEscalation = grant
    }

    /// Marks the approval as really used once the effect started. A start that only ran the effect
    /// check (a switch, a restore, a direct start without a plan) reserves and consumes in one step, so
    /// the approval still serves exactly one run instead of staying free for the next start (review 5,
    /// point 5).
    public mutating func consumeSpendingEscalation(
        delegation: String, projectID: String? = nil, at date: Date = Date(),
    ) {
        guard var grant = spendingEscalation, grant.consumedAt == nil else { return }
        if grant.usedBy == nil {
            grant.reserve(delegation: delegation, projectID: projectID, at: date)
        }
        guard grant.usedBy == delegation else { return }
        grant.consume(at: date)
        spendingEscalation = grant
    }

    /// Nil means unlimited, including settings saved before the explicit limit removal.
    public var subagentCapacity: Int? {
        nil
    }

    public init(
        enabled: Bool = false,
        mode: OrchestrationMode = .observe,
        orchestratorAccountID: AccountID? = nil,
        orchestratorThreadID: String? = nil,
        orchestratorHistoryAccountID: AccountID? = nil,
        selectedSessions: [OrchestrationSessionIdentity] = [],
        modelStrategy: OrchestrationModelStrategy = .init(),
        policy: OrchestrationPolicy = .init(),
        tokenBudget: Int? = nil,
    ) {
        self.enabled = enabled
        self.mode = mode
        self.orchestratorAccountID = orchestratorAccountID
        self.orchestratorThreadID = orchestratorThreadID
        self.orchestratorHistoryAccountID = orchestratorHistoryAccountID
        self.selectedSessions = selectedSessions
        self.modelStrategy = modelStrategy
        self.policy = policy
        self.tokenBudget = tokenBudget
    }
}
