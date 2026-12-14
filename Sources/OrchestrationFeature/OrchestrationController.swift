import CoreDomain
import Foundation
import Observation
import PersistenceAPI

@MainActor
@Observable
public final class OrchestrationController {
    public internal(set) var state = OrchestrationState() {
        didSet { // without `oldValue`: mutations stay in place
            responsibleIdentities = nil
            tasksByID = nil
            stateChangeCount &+= 1
            let settings = state.settings
            if lastFactsTasks != state.tasks
                || lastFactsSelectedSessions != settings.selectedSessions
                || lastFactsProjectLeads != settings.projectLeads
                || lastFactsProjectLeadAssignments != settings.projectLeadAssignments {
                lastFactsTasks = state.tasks
                lastFactsSelectedSessions = settings.selectedSessions
                lastFactsProjectLeads = settings.projectLeads
                lastFactsProjectLeadAssignments = settings.projectLeadAssignments
                sessionFactsStateRevision &+= 1
            }
        }
    }

    /// Counts changes of `state`, for indexes derived from it outside this module.
    @ObservationIgnored public private(set) var stateChangeCount = 0
    /// Increments only when task or session-fact slices change; ignores chat, calls, journal, etc.
    @ObservationIgnored public private(set) var sessionFactsStateRevision = 0
    @ObservationIgnored private var lastFactsTasks: [OrchestrationTask] = []
    @ObservationIgnored private var lastFactsSelectedSessions: [OrchestrationSessionIdentity] = []
    @ObservationIgnored private var lastFactsProjectLeads: [ProjectLeadBinding]?
    @ObservationIgnored private var lastFactsProjectLeadAssignments: [ProjectLeadAssignment]?

    /// See `responsibleIdentity(forSession:)`; nil after every change of `state`.
    @ObservationIgnored var responsibleIdentities: [SessionID: OrchestrationSessionIdentity]?
    /// See `taskIndex(for:)`; nil after every change of `state`.
    @ObservationIgnored var tasksByID: [OrchestrationTaskID: Int]?
    public internal(set) var isPaused = true
    public internal(set) var isEvaluating = false {
        didSet {
            if oldValue, !isEvaluating {
                finishEvaluationWaiters()
            }
        }
    }

    /// Direct chat waits behind an active assessment.
    public var isWaitingToAnswerChat: Bool {
        get { chatQueue.isWaitingToAnswerChat }
        set { chatQueue.isWaitingToAnswerChat = newValue }
    }

    public var isAnsweringChat: Bool {
        get { chatQueue.isAnsweringChat }
        set { chatQueue.isAnsweringChat = newValue }
    }

    public var queuedChatCount: Int {
        get { chatQueue.queuedChatCount }
        set { chatQueue.queuedChatCount = newValue }
    }

    public var chatStatusStartedAt: Date? {
        get { chatQueue.chatStatusStartedAt }
        set { chatQueue.chatStatusStartedAt = newValue }
    }

    public internal(set) var isRefreshingSnapshots = false
    public internal(set) var notice: String?
    public internal(set) var lastCheckedAt: Date?
    public internal(set) var evaluationCount = 0
    public internal(set) var lastContextCharacters = 0
    public var quotaStatuses: [AccountID: OrchestrationQuotaStatus] {
        get { quotaCoordinator.quotaStatuses }
        set { quotaCoordinator.quotaStatuses = newValue }
    }

    /// The coordinator account answered HTTP 429 at this time: assessments wait out the backoff on
    /// that account while the app moves the coordinator to an account with quota.
    public var rateLimited: OrchestrationRateLimit? {
        get { quotaCoordinator.rateLimited }
        set { quotaCoordinator.rateLimited = newValue }
    }

    /// The account the coordinator actually runs on (a Claude coordinator's Claude account), set by the
    /// app; a 429 is recorded against it so a later account switch does not inherit the backoff.
    @ObservationIgnored public var effectiveCoordinatorAccount: (@MainActor () -> AccountID?)?

    let runtime: any OrchestrationRuntime
    let persistence: any OrchestrationPersistence
    let quotaReader: (any OrchestrationQuotaReading)?
    @ObservationIgnored let chatQueue = OrchestrationChatQueue()
    @ObservationIgnored let quotaCoordinator: OrchestrationQuotaCoordinator
    @ObservationIgnored var contexts: [OrchestrationSessionIdentity: OrchestrationSessionContext] = [:]
    @ObservationIgnored var snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot] = [:]
    @ObservationIgnored var pending: [OrchestrationTaskID] = []
    @ObservationIgnored var dependencyRefreshes = Set<OrchestrationTaskID>()
    @ObservationIgnored var generation = 0
    @ObservationIgnored var controlGeneration = 0 // see ChatRunGeneration
    @ObservationIgnored var didLoad = false
    @ObservationIgnored var hasUnpersistedSessionAssignment = false
    /// Sessions whose tasks wait in the task history store; reopening them restores those tasks.
    @ObservationIgnored var parkedSessions = Set<SessionID>()
    @ObservationIgnored var taskHistoryMove: Task<Void, Never>?
    @ObservationIgnored var lastTaskHistoryPass = Date.distantPast
    @ObservationIgnored var pendingProjectLeadUpdates = Set<ProjectID>()
    @ObservationIgnored var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored var evaluationTask: Task<Void, Never>?
    @ObservationIgnored var evaluationID: UUID?
    @ObservationIgnored var evaluationWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Abandoned native reads per session that have not returned yet; none starts beside them.
    @ObservationIgnored var overdueSnapshotReads: [OrchestrationSessionIdentity: Int] = [:]
    @ObservationIgnored var attentionProbe: Task<Void, Never>?
    /// Set when a session server stopped answering; the app reconnects via its resume path.
    public internal(set) var reconnectRequested = false
    /// Read-only status reads for display (sidebar, questions); they never change task state.
    public internal(set) var liveSnapshots: [SessionID: OrchestrationRuntimeSnapshot] = [:]
    @ObservationIgnored var delivering = Set<OrchestrationSessionIdentity>()
    /// The Claude coordinator login's model IDs, last read for a derived routine model.
    public internal(set) var coordinatorModelIDs: [String] = []
    @ObservationIgnored var eventTask: Task<Void, Never>?
    /// Carries out what the coordinator decided, bound to the asking session and original user text.
    @ObservationIgnored public var claudeMigrationHandler: (@MainActor (String) -> Void)?
    @ObservationIgnored public var actionHandler: (@MainActor ([OrchestratorAction], SessionID?, String?) async
        -> OrchestratorActionReceipt)?
    @ObservationIgnored public var mailReadHandler: (@MainActor (OrchestratorMailRequest) async throws -> String)?
    /// Carries the durable intake ID separately from model-produced actions.
    @ObservationIgnored public var requestActionHandler: (@MainActor ([OrchestratorAction], String, UUID) async
        -> OrchestratorActionReceipt)?
    /// Restores the original target before snapshotting; never transfers an action's permission.
    @ObservationIgnored public var deliveryPreparation: (@MainActor (
        OrchestrationDecision, OrchestrationSessionContext,
        @escaping @MainActor @Sendable () async throws -> Void, @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> Void)?
    /// Separate typed port: automatic assessments cannot execute arbitrary chat actions.
    @ObservationIgnored public var independentWorkExecutor: (@MainActor (
        OrchestrationDecision, OrchestrationSessionContext, @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> OrchestrationIndependentWorkReceipt)?
    @ObservationIgnored public var independentWorkReconciler: (@MainActor (OrchestrationDecision) async throws
        -> OrchestrationIndependentWorkReceipt?)?
    @ObservationIgnored var independentWorkReviewedTasks = Set<OrchestrationTaskID>()
    @ObservationIgnored var independentWorkReconciledRevisions: [UUID: String] = [:]
    @ObservationIgnored var independentWorkAssessments: [OrchestrationTaskID: (key: String, revision: Int)] = [:]
    /// The first decision instance before a coordinator round; nil keeps every session in the round.
    @ObservationIgnored public var triage: (any OrchestrationSessionTriaging)?
    /// Projects, sessions and providers the coordinator may act on, kept current by the app.
    @ObservationIgnored public var cockpitInventory = ""
    @ObservationIgnored public var refreshCockpitInventory: (@MainActor ([OrchestrationSessionIdentity]) async
        -> String)?
    /// The user's standing instruction for every session, read at each coordinator call.
    @ObservationIgnored public var standingInstruction: @MainActor () -> String = { "" }
    /// The orchestrator's role file (D2b), read off the main actor; nil keeps the built-in instructions alone.
    @ObservationIgnored public var roleInstruction: @MainActor () async -> String? = { nil }
    /// App-level stop authority, injected by the composition root.
    @ObservationIgnored public var workAllowed: @MainActor () -> Bool = { true }
    /// Sessions that get the strict publishing check: the project-independent chats (ADR 0026).
    @ObservationIgnored public var guardsPublishingStrictly: (@MainActor (SessionID) -> Bool)?
    @ObservationIgnored public var chatFolder: (@MainActor (SessionID) -> String?)?
    /// Holds delivery while the user or YOLO owns the session's open question.
    @ObservationIgnored public var deliveryHold: (@MainActor (SessionID) -> OrchestrationDeliveryHold?)?
    /// The user's answers to the sessions' own questions, for escalations and reply questions.
    @ObservationIgnored var userAnswers = OrchestrationUserAnswers()
    /// Last coordinator delivery; an older user answer must not be typed on top of it.
    @ObservationIgnored public internal(set) var coordinatorReached: [SessionID: Date] = [:]
    /// When the coordinator last answered the session's open question for the user (`.answer`). A
    /// follow-up or a wrap-up that reached the session is a delivery, not such an answer.
    @ObservationIgnored public internal(set) var coordinatorAnswered: [SessionID: Date] = [:]
    /// Answered questions, retained until the task catches up, prevent repeated questions.
    @ObservationIgnored var answeredQuestions: [OrchestrationTaskID: AnsweredQuestion] = [:]
    @ObservationIgnored public internal(set) var suggestedAnswers: [SessionID: OrchestrationSuggestedAnswers] = [:]
    @ObservationIgnored var saveTask: Task<Int, Error>?
    @ObservationIgnored var coordinatorFailures = 0
    /// Large coordinator context: the next call starts a fresh thread with a state snapshot.
    @ObservationIgnored var startsFreshCoordinator = false
    @ObservationIgnored var isTransferringCoordinator = false
    /// Tasks whose open user decision was already assessed on the stronger model.
    @ObservationIgnored var escalatedDecisions = Set<OrchestrationTaskID>()
    /// Last coordinator configuration change; earlier calls used the old model, provider or account.
    public internal(set) var coordinatorChangedAt = Date.distantPast

    public init(
        runtime: any OrchestrationRuntime, persistence: any OrchestrationPersistence,
        quotaReader: (any OrchestrationQuotaReading)? = nil,
    ) {
        self.runtime = runtime
        self.persistence = persistence
        self.quotaReader = quotaReader
        quotaCoordinator = OrchestrationQuotaCoordinator(runtime: runtime, quotaReader: quotaReader)
    }
}

public extension OrchestrationController {
    /// Atomically claims the one-off approval for exactly this delegation (review 6, point 6). The
    /// check and the local assignment happen in one main-actor step before any await, so two parallel
    /// starts cannot both obtain the same free approval. A planning check reserves it, the effect
    /// consumes it; a request whose reservation belongs to another delegation gets `false`.
    func claimSpendingEscalation(
        delegation: String, projectID: String?, consume: Bool,
    ) async -> Bool {
        guard state.settings.spendingEscalation != nil else { return true }
        var claimed = state.settings
        claimed.reserveSpendingEscalation(delegation: delegation, projectID: projectID)
        if consume {
            claimed.consumeSpendingEscalation(delegation: delegation, projectID: projectID)
        }
        guard claimed.spendingEscalation?.usedBy == delegation else { return false }
        state.settings = claimed
        return await updateSettings(claimed)
    }

    @discardableResult
    func updateSettings(
        _ settings: OrchestrationSettings, authorize: (@Sendable () async throws -> Void)? = nil,
    ) async -> Bool {
        do { try await authorize?() } catch { fail(error); return false }
        guard validateAccountReserves(settings) else { return false }
        let previous = state.settings
        let wasRunning = !isPaused
        await prepareForSettingsUpdate()
        do { try await authorize?() } catch { fail(error); return false }
        applyUpdatedSettings(settings, previous: previous)
        do { try await persist() } catch { fail(error); return false }
        startQuotaMonitoring()
        // Applying settings is no reason to stop: a running coordinator goes on with them.
        if wasRunning {
            do { try await authorize?() } catch { fail(error); return false }
            await resume()
        }
        return true
    }

    private func prepareForSettingsUpdate() async {
        generation += 1
        controlGeneration += 1
        evaluationTask?.cancel()
        evaluationTask = nil
        evaluationID = nil
        await runtime.cancelEvaluation()
    }

    private func applyUpdatedSettings(_ settings: OrchestrationSettings, previous: OrchestrationSettings) {
        var updated = settings
        // A settings draft can outlive a native context rollover while its panel stays open.
        if !Self.changesCoordinator(from: state.settings, to: updated),
           updated.orchestratorHistoryAccountID == state.settings.orchestratorHistoryAccountID {
            updated.orchestratorThreadID = state.settings.orchestratorThreadID
        }
        updated.projectLeads = state.settings.projectLeads
        updated.projectLeadAssignments = state.settings.projectLeadAssignments
        // An open settings draft must not restore an approval that is already reserved or spent
        // (review 7, W5): only a still unused grant may be replaced by the draft.
        updated.spendingEscalation = updated.spendingEscalationInLine(with: state.settings)
        updated.policy.version = state.settings.policy.version + 1
        state.settings = updated
        if Self.changesCoordinator(from: previous, to: updated) {
            // The new model starts from a fresh thread with the journal summary, and an open
            // decision may escalate once more on it.
            startsFreshCoordinator = true
            coordinatorChangedAt = Date()
            escalatedDecisions.removeAll()
            coordinatorFailures = 0
        }
        isPaused = true
        stopEvents()
        let selectedSessions = Set(updated.selectedSessions)
        dependencyRefreshes.formUnion(state.tasks.filter { task in
            !task.isArchived && task.responsibleSession.map { selectedSessions.contains($0) } == true
        }.map(\.id))
        invalidatePendingDecisions()
    }

    func select(_ context: OrchestrationSessionContext, instruction: String) async {
        guard !state.settings.selectedSessions.contains(context.identity),
              context.identity.threadID != state.settings.orchestratorThreadID else { return }
        contexts[context.identity] = context
        state.settings.selectedSessions.append(context.identity)
        state.tasks.append(OrchestrationTask(
            source: .init(kind: .explicitInstruction, reference: "user", goal: instruction),
            projectReferences: [context.workingDirectory.path], responsibleSession: context.identity,
            involvedSessions: [context.identity], snapshot: .init(revision: 0, capturedAt: Date()),
            modelStrategy: .init(kind: .automatic, selection: context.model),
        ))
        generation += 1
        do {
            try await persist()
            startQuotaMonitoring()
            enqueueSelected()
            scheduleEvaluation()
        } catch { fail(error) }
    }
}
