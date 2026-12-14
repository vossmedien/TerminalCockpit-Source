import AppKit
import CockpitInboxFeature
import CompanionAPI
import CompanionFeature
import CoreDomain
import Foundation
import LeitstandFeature
import OrchestrationFeature
import VoiceConversationAPI

extension CockpitRootView {
    /// One companion tick; old iPhone pictures leave even when off, `mirroring: false` skips snapshot and mirror.
    func companionTick(mirroring: Bool = true) async {
        await CompanionSyncCoordinator.forWindow(windowRegistry).tick(
            mirroring: mirroring, dependencies: companionSyncDependencies(),
        )
    }

    func publishQuestionsToCompanion(now: Date = Date(), refreshing: Bool = true) async {
        await CompanionSyncCoordinator.forWindow(windowRegistry).publishQuestions(
            now: now, refreshing: refreshing, dependencies: companionSyncDependencies(),
        )
    }

    func companionSnapshot(now: Date = Date()) async -> CompanionMacSnapshot {
        await CompanionSyncCoordinator.forWindow(windowRegistry).snapshot(
            now: now, dependencies: companionSyncDependencies(),
        )
    }

    static func companionPause() async {
        await CompanionSyncCoordinator.pause()
    }

    /// A request typed in a tile keeps its origin, so the iPhone does not show it as the user's own.
    func companionChatMessage(_ message: OrchestrationChatMessage) -> CompanionChatMessage {
        let correlationID = message.role == .user ? message.id : message.inReplyTo
        let voice = correlationID.flatMap { VoiceDispatchLedger.metadata(for: $0) }
        var mirrored = CompanionChatMessage(
            messageID: message.id, role: message.role == .user ? .user : .coordinator,
            source: voice?.fromPhone == true ? .iPhoneVoice : .mac,
            text: message.relayedBody ?? message.text, createdAt: message.createdAt,
            requestID: voice?.request.id, conversationID: voice?.request.conversationID,
            turnID: voice?.request.turnID,
        )
        mirrored.origin = message.sessionOrigin
        mirrored.originSessionID = message.originSessionID?.rawValue
        mirrored.failed = message.outcome == .failed ? true : nil
        mirrored.inReplyTo = message.isCockpitEvent ? nil : message.inReplyTo
        mirrored.informationalProvenance = message.provenance?.rawValue
            ?? (message.isOperatorTask ? CompanionChatMessage.operatorTaskProvenance : nil)
        mirrored.workerReportFileName = message.workerReportFileName
        mirrored.workerReportFileDigest = message.workerReportFileDigest
        mirrored.workerReportAwaitingAcknowledgement = message.workerReportAwaitingAcknowledgement
        return mirrored
    }

    /// Every question is answerable on the iPhone: the Mac carries a choice out in the terminal the
    /// way its own cards do, so a terminal dialog travels with its options instead of as "Mac only".
    func companionQuestion(_ question: CockpitQuestion, now: Date) -> CompanionQuestion {
        let item = inboxQuestionOccurrence(question).flatMap { automation?.inboxProjection.item(for: $0) }
        let route: CompanionQuestion.Route = switch question.route {
        case .orchestration: .orchestration
        case .terminal, .codexAsync, .goalWait, .openOnly: .terminal
        case .delegation: .delegation
        }
        if let session = workspaceSessions.first(where: { $0.id == question.sessionID }) {
            CockpitCompanionLateAnswer.remember(question.id, session: session)
        }
        var mirrored = CompanionQuestion(
            questionID: question.id, sessionID: question.sessionID.rawValue, project: question.asker,
            text: question.completeText, route: route,
            askedAt: item?.event.createdAt ?? CockpitCompanion.shared.askedAt(question.id, now: now),
            isTimeSensitive: question.route == .openOnly || route == .delegation,
        )
        mirrored.kind = Self.companionKind(question)
        let choices = question.choices.filter { $0 != question.freeTextChoice }
        mirrored.choices = choices.isEmpty ? nil : choices.map {
            .init(number: $0.number, label: $0.label, detail: question.detail(of: $0))
        }
        mirrored.choicePrompt = question.dialog == nil ? question.readableChoicePrompt : question.presentedText.ask
        mirrored.stepTitle = question.dialogTitle
        mirrored.pageKey = question.apiQuestionPageKey ?? (question.choices.isEmpty
            ? nil : TerminalChoicePage.key(prompt: question.choicePrompt, options: question.choices))
        let listHidden = question.question.contains(TerminalChoicePage.hiddenListPrompt)
        mirrored.allowsFreeText = question.route == .openOnly
            ? question.freeTextChoice != nil || (question.choices.isEmpty && !listHidden) : nil
        mirrored.offerTextChoices(of: question)
        mirrored.isSensitive = OrchestrationProtectedGround.concerns(question.completeText)
            || OrchestrationYoloPolicy.isSensitive(question.completeText)
        mirrored.isDelivering = questionCenter.isDelivering(question.id) ? true : nil
        mirrored.inboxEventID = item?.id
        mirrored.inboxDispositionRevision = item?.disposition.revision
        mirrored.shortID = Self.companionShortID(
            inboxEventID: item?.id, questionID: question.id, shortIDs: Self.publishedShortIDsByEventID(),
        )
        mirrored.isAttentionSuppressed = item?.disposition.suppressesAttention(at: now) == true
            || !CockpitNotificationTargets.reachesPhone() ? true : nil
        return mirrored
    }

    static func companionKind(_ question: CockpitQuestion) -> CompanionQuestion.Kind {
        switch question.route {
        case .delegation: .delegation
        case .goalWait: .goalWait
        case .openOnly: .dialog
        case .terminal, .orchestration, .codexAsync: question.choices.isEmpty ? .question : .dialog
        }
    }

    func companionProviderTitle(for session: WorkspaceSession) -> String {
        if session.isClaudeSession {
            return "Claude"
        }
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        return RuntimeProviderCatalog.companionTitle(
            RuntimeProviderCatalog.provider(of: session.accountID, deepSeekAccountIDs: deepSeek),
        )
    }

    func companionSession(
        _ session: WorkspaceSession, task: OrchestrationTask?, signals: SessionStatus.Signals, asksApproval: Bool,
        batch: CompanionSessionBatch,
    ) -> CompanionSessionSnapshot {
        let live = orchestration?.liveSnapshots[session.id]
        let link = CockpitWorkerLinks.shared.links[session.id]
        let goal = task.map(\.source.goal) ?? (session.isClaudeSession ? CockpitClaudeGoals.goal(for: session.id) : nil)
        let provider = companionProviderTitle(for: session)
        let model = session.displayModel(live: live?.configuredModel?.model, snapshot: task?.snapshot.model)
        let info = SessionRuntimeMonitor.shared.info(for: session.id)
        let shared = SessionStatus.resolve(signals)
        let named = session.isClaudeSession ? ClaudeSessionSupport.title(for: model) : model
        var snapshot = CompanionSessionSnapshot(
            sessionID: session.id.rawValue, project: session.project, title: session.session, provider: provider,
            model: info?.model ?? (named.isEmpty ? nil : named),
            account: session.account.isEmpty ? nil : session.account,
            status: CompanionStatusMapping.legacy(shared, asksApproval: asksApproval),
            statusSince: CockpitQuestionLoop.waitingSince[session.id], goal: goal.flatMap { $0.isEmpty ? nil : $0 },
            quota: canvasQuota(session).map { $0 / 100 }, isPaused: signals.isGoalPaused,
            originSessionID: link?.parent.rawValue, branch: link?.branch,
            messages: companionMessages(session, live, batch),
        )
        snapshot.sourceAccountID = session.accountID.rawValue
        snapshot.sourceThreadID = session.threadID
        snapshot.isChat = isChat(session) ? true : nil
        snapshot.modelDetail = info?.detail
        snapshot.processRunning = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        snapshot.goalStatus = companionGoalStatus(session: session, task: task, live: live)
        snapshot = addingCompanionNativeWork(to: snapshot, session: session)
        snapshot.observation = companionSessionObservation(session: session, task: task, live: live)
        CompanionStatusMapping.describe(shared, signals: signals, in: &snapshot)
        if !signals.isScopeStopped {
            Self.applyResourceState(CockpitResourceComposition.shared.state(for: session.id), to: &snapshot)
        }
        var row = addingCompanionFileLinks(to: snapshot, session: session)
        row.summary = summaries.result(for: session)
        return row
    }

    func companionOrchestrator(now: Date) async -> CompanionOrchestratorSnapshot? {
        guard let orchestration else { return nil }
        let settings = orchestration.state.settings
        let today = Calendar.current.startOfDay(for: now)
        let tokens = (orchestration.state.calls ?? []).filter { $0.date >= today }.reduce(0) { $0 + $1.usage.total }
        let quota = CockpitCompanionQuota.remaining(
            accountID: settings.orchestratorAccountID,
            state: settings.orchestratorAccountID.flatMap { usageController.state(for: $0) }, now: now,
        )
        var snapshot = CompanionOrchestratorSnapshot(
            isEnabled: settings.enabled,
            mode: CompanionOrchestrationMode(rawValue: settings.mode.rawValue) ?? .observe,
            isPaused: orchestration.isPaused, supervisedSessionIDs: settings.selectedSessions.map(\.sessionID.rawValue),
            quota: quota, tokensToday: tokens, delegations: [], overlaps: [],
        )
        snapshot.observation = companionOrchestratorObservation(orchestration, now: now)
        await Self.companionPause()
        snapshot.projects = companionProjectCoordinationSnapshots(now: now)
        await Self.companionPause()
        await WorkflowTaskProjectionMemo.prepare(state: orchestration.state)
        addCompanionNewSessionProjects(to: &snapshot, orchestration: orchestration)
        await Self.companionPause()
        snapshot.quotas = Self.companionQuotas(leitstandUsageRows(now: now), observedAt: now)
        return snapshot
    }

    /// The dashboard's usage rows as they are, so the iPhone and the web count the same (TC#131).
    nonisolated static func companionQuotas(_ rows: [LeitstandUsageRow], observedAt: Date) -> CompanionQuotaDigest {
        CompanionQuotaDigest(observedAt: observedAt, accounts: rows.map { row in
            .init(
                id: row.id, alias: row.account, provider: row.provider, inUse: row.inUse,
                windows: row.windows.map { .init(label: $0.label, remaining: $0.remaining, resetsAt: $0.resetsAt) },
            )
        })
    }
}
