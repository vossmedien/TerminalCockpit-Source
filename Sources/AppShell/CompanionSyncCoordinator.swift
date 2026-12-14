import CompanionAPI
import CompanionFeature
import CoreDomain
import Foundation
import VoiceConversationAPI

/// Coordinates iPhone companion tick orchestration, pairing checks, snapshot assembly pacing
/// (12-session yields), question publishing, heartbeat/bindings, and command dispatch off `CockpitRootView`.
@MainActor
final class CompanionSyncCoordinator {
    static let sessionBatchSize = 12
    private static let instances = NSMapTable<CockpitWindowRegistry, CompanionSyncCoordinator>.weakToStrongObjects()

    static func forWindow(_ registry: CockpitWindowRegistry) -> CompanionSyncCoordinator {
        if let existing = instances.object(forKey: registry) {
            return existing
        }
        let created = CompanionSyncCoordinator()
        instances.setObject(created, forKey: registry)
        return created
    }

    /// Lets the run loop draw a frame between snapshot parts; a timer, so the main queue drains first.
    static func pause() async {
        try? await Task.sleep(for: .milliseconds(4))
        await CockpitInteractionQuiet.untilQuiet()
    }

    func tick(mirroring: Bool = true, now: Date = Date(), dependencies deps: Dependencies) async {
        deps.runImageCleanup()
        guard deps.isPrimaryWindow() else { return }
        guard deps.level() != .off, !deps.isPairing() else {
            if deps.demandsEvents() {
                deps.refreshHistory()
            } else {
                deps.clearHistory()
            }
            return
        }
        deps.refreshHistory()
        deps.settleQueuedInstructions()
        guard mirroring else { return }
        // Without a confirmed pair nothing can be mirrored; skip the keychain and CloudKit work.
        guard await deps.pairingAllowsSync() else {
            if deps.takeMissingPairNotice() {
                deps.showMissingPairNotice()
            }
            return
        }
        deps.refreshProjectLeadReplies()
        let snapshot = await snapshot(now: now, dependencies: deps)
        deps.noteWatchdog()
        await syncBridge(dependencies: deps, snapshot: snapshot)
        if deps.bridgeHasError() {
            deps.notePairingMayHaveChanged()
        }
    }

    func publishQuestions(
        now: Date = Date(), refreshing: Bool = true, dependencies deps: Dependencies,
    ) async {
        let level = deps.level()
        guard level != .off, !deps.isPairing(), deps.isPairingActive(), deps.isPrimaryWindow() else { return }
        if refreshing {
            deps.refreshQuestionCenter(now)
        }
        await deps.publishQuestions(deps.companionQuestions(now), level, now)
    }

    func snapshot(now: Date = Date(), dependencies deps: Dependencies) async -> CompanionMacSnapshot {
        let questions = deps.companionQuestions(now)
        let build = deps.appBuild()
        let chat = deps.mirror.chatMessages()
        let sessions = await sessionsInParts(now: now, dependencies: deps)
        let orchestrator = await deps.mirror.orchestratorSnapshot(now)
        await deps.pause()
        return CompanionMacSnapshot(
            macName: deps.macName(), appBuild: build,
            sessions: sessions, orchestrator: orchestrator, questions: questions,
            chat: chat.sorted { $0.createdAt < $1.createdAt },
            inbox: deps.mirror.inboxEvents(now),
        )
    }

    func sessionsInParts(
        now: Date = Date(), dependencies deps: Dependencies,
    ) async -> [CompanionSessionSnapshot] {
        let asking = deps.mirror.askingSessionIDs()
        let allSessions = deps.mirror.allWorkspaceSessions()
        let included = allSessions.filter { session in
            CompanionMirrorSelection.includes(
                isOpen: deps.mirror.isVisibleSession(session.id) || asking.contains(session.id),
                isRunning: deps.mirror.isRunningSession(session.id),
                lastActivity: max(session.displayedActivityAt, session.updatedAt),
                now: now,
            )
        }
        let inputs = deps.mirror.sessionInputs()
        var rows: [CompanionSessionSnapshot] = []
        for start in stride(from: 0, to: included.count, by: Self.sessionBatchSize) {
            await deps.pause()
            let batch = Array(included[start ..< min(start + Self.sessionBatchSize, included.count)])
            rows += deps.mirror.projectSessions(batch, inputs).map { row in
                var mirrored = row
                mirrored.summary = nil
                return mirrored
            }
        }
        deps.mirror.retainSessionMemo(Set(allSessions.map(\.id)))
        return rows
    }

    func publishHeartbeat(dependencies deps: Dependencies) async {
        let level = deps.level()
        guard deps.isPrimaryWindow(), level != .off, !deps.isPairing(),
              await deps.pairingAllowsSync() else { return }
        deps.bridge.setDashboardURL(deps.dashboardURL())
        await deps.bridge.publishHeartbeat(deps.macName(), deps.appBuild(), level)
    }

    func laneArrived(dependencies deps: Dependencies) async {
        for _ in 0 ..< 5 where deps.laneHasWaiting() {
            _ = await receive(dependencies: deps)
            guard deps.laneHasWaiting() else { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    func refreshBindings(dependencies deps: Dependencies) async {
        guard deps.isPrimaryWindow(), deps.level() != .off, !deps.isPairing(),
              await deps.pairingAllowsSync() else { return }
        await deps.refreshBindings()
    }
}

extension CompanionSyncCoordinator {
    typealias CommandExecutor = @MainActor (CompanionCommand) async -> CompanionCommandResult.Reason?
    typealias VoiceExecutor = @MainActor (VoiceBackendRequest) async -> VoiceBackendReply
    typealias ExecutionHandler =
        @MainActor (CompanionCommand, CockpitCompanionExecution) async -> CompanionCommandResult.Reason?
    typealias TextExecutionHandler =
        @MainActor (CompanionCommand, String, CockpitCompanionExecution) async -> CompanionCommandResult.Reason?

    struct CommandDispatch {
        var makeExecution: @MainActor (CompanionCommand) throws -> CockpitCompanionExecution
        var permitsCommandNow: @MainActor (CompanionCommand) -> Bool
        var updateInbox: ExecutionHandler
        var historyCommand: ExecutionHandler
        var boardCommand: ExecutionHandler
        var answerQuestion: @MainActor (CompanionCommand, String, Bool, CockpitCompanionExecution) async
            -> CompanionCommandResult.Reason?
        var sessionCommand: TextExecutionHandler
        var orchestrationCommand: TextExecutionHandler
        var newSession: ExecutionHandler
        var chooseOption: @MainActor (CompanionCommand, Int?, String?, CockpitCompanionExecution) async
            -> CompanionCommandResult.Reason?
        var executeVoice: VoiceExecutor
        var executeBound: CommandExecutor
    }

    struct MirrorSources {
        var allWorkspaceSessions: @MainActor () -> [WorkspaceSession]
        var isVisibleSession: @MainActor (SessionID) -> Bool
        var isRunningSession: @MainActor (SessionID) -> Bool
        var askingSessionIDs: @MainActor () -> Set<SessionID>
        var sessionInputs: @MainActor () -> CompanionSessionInputs
        var projectSessions: @MainActor ([WorkspaceSession], CompanionSessionInputs) -> [CompanionSessionSnapshot]
        var retainSessionMemo: @MainActor (Set<SessionID>) -> Void
        var orchestratorSnapshot: @MainActor (Date) async -> CompanionOrchestratorSnapshot?
        var chatMessages: @MainActor () -> [CompanionChatMessage]
        var inboxEvents: @MainActor (Date) -> [CompanionInboxEvent]
    }

    struct BridgeOperations {
        var setDashboardURL: @MainActor (String?) -> Void
        var publishHeartbeat: @MainActor (String, String, CompanionAccessLevel) async -> Void
        var syncBridge: @MainActor (
            CompanionMacSnapshot, CompanionAccessLevel,
            @escaping CommandExecutor, @escaping VoiceExecutor, @escaping CommandExecutor,
        ) async -> Void
        var receiveBridge: @MainActor (
            CompanionAccessLevel,
            @escaping CommandExecutor, @escaping VoiceExecutor, @escaping CommandExecutor,
        ) async -> CompanionReceiveReport
        var notePacer: @MainActor (CompanionReceiveReport, Date, @escaping @MainActor () async -> Bool) -> Void
        var noteInterruptedChats: @MainActor () async -> Void
    }

    struct Dependencies {
        var isPrimaryWindow: @MainActor () -> Bool
        var level: @MainActor () -> CompanionAccessLevel
        var isPairing: @MainActor () -> Bool
        var isPairingActive: @MainActor () -> Bool
        var pairingAllowsSync: @MainActor () async -> Bool
        var takeMissingPairNotice: @MainActor () -> Bool
        var showMissingPairNotice: @MainActor () -> Void
        var notePairingMayHaveChanged: @MainActor () -> Void
        var bridgeHasError: @MainActor () -> Bool
        var demandsEvents: @MainActor () -> Bool
        var laneHasWaiting: @MainActor () -> Bool
        var runImageCleanup: @MainActor () -> Void
        var refreshHistory: @MainActor () -> Void
        var clearHistory: @MainActor () -> Void
        var settleQueuedInstructions: @MainActor () -> Void
        var hasWatchedQueuedInstructions: @MainActor () -> Bool
        var refreshProjectLeadReplies: @MainActor () -> Void
        var refreshBindings: @MainActor () async -> Void
        var refreshQuestionCenter: @MainActor (Date) -> Void
        var companionQuestions: @MainActor (Date) -> [CompanionQuestion]
        var publishQuestions: @MainActor ([CompanionQuestion], CompanionAccessLevel, Date) async -> Void
        var appBuild: @MainActor () -> String
        var macName: @MainActor () -> String
        var dashboardURL: @MainActor () -> String?
        var mirror: MirrorSources
        var bridge: BridgeOperations
        var noteWatchdog: @MainActor () -> Void = { CockpitLoopSlotWatchdog.step("companion sync") }
        var pause: @MainActor () async -> Void = { await CompanionSyncCoordinator.pause() }
        var dispatch: CommandDispatch
    }

    func syncBridge(dependencies deps: Dependencies, snapshot: CompanionMacSnapshot) async {
        await deps.bridge.syncBridge(
            snapshot, deps.level(),
            { await self.executeCommand($0, dependencies: deps) },
            deps.dispatch.executeVoice, deps.dispatch.executeBound,
        )
        await deps.bridge.noteInterruptedChats()
    }

    @discardableResult
    func receive(now: Date = Date(), dependencies deps: Dependencies) async -> Bool {
        let level = deps.level()
        guard deps.isPrimaryWindow(), level != .off, !deps.isPairing(),
              await deps.pairingAllowsSync() else { return false }
        let report = await deps.bridge.receiveBridge(
            level, { await self.executeCommand($0, dependencies: deps) },
            deps.dispatch.executeVoice, deps.dispatch.executeBound,
        )
        deps.bridge.notePacer(report, now) { await self.receive(dependencies: deps) }
        if deps.hasWatchedQueuedInstructions() {
            deps.settleQueuedInstructions()
        }
        return true
    }

    func execute(
        _ command: CompanionCommand, execution: CockpitCompanionExecution, dispatch: CommandDispatch,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, dispatch.permitsCommandNow(command) else { return .notPermitted }
        let text = command.text ?? ""
        switch command.action {
        case .updateInboxDisposition: return await dispatch.updateInbox(command, execution)
        case .readSessionFile, .summarizeSession, .cancelSessionSummary:
            return await dispatch.historyCommand(command, execution)
        case .captureTask, .boardVerdict: return await dispatch.boardCommand(command, execution)
        case .answerQuestion, .approveDelegation, .declineDelegation, .chooseOption:
            return await executeQuestionAction(command, text: text, execution: execution, dispatch: dispatch)
        case .instructSession, .pauseSession, .resumeSession:
            return await dispatch.sessionCommand(command, text, execution)
        case .chat, .pauseOrchestration, .resumeOrchestration, .setOrchestrationMode:
            return await dispatch.orchestrationCommand(command, text, execution)
        case .startSession: return await dispatch.newSession(command, execution)
        case .projectChat, .instructBoundSession, .pauseBoundSession, .resumeBoundSession,
             .changeSessionModel, .repairSession, .manageSchedule, .archiveWorkflowTask:
            return .notPermitted
        }
    }

    private func executeQuestionAction(
        _ command: CompanionCommand, text: String, execution: CockpitCompanionExecution, dispatch: CommandDispatch,
    ) async -> CompanionCommandResult.Reason? {
        switch command.action {
        case .answerQuestion: return await dispatch.answerQuestion(command, text, false, execution)
        case .approveDelegation, .declineDelegation:
            return await dispatch.answerQuestion(
                command, command.action == .approveDelegation ? "ja" : "nein", true, execution,
            )
        case .chooseOption:
            let parts = text.components(separatedBy: CompanionQuestion.pageSeparator)
            return await dispatch.chooseOption(
                command, Int(parts[0].trimmingCharacters(in: .whitespaces)),
                parts.count > 1 ? parts[1] : nil, execution,
            )
        default: return .notPermitted
        }
    }

    private func executeCommand(_ command: CompanionCommand, dependencies deps: Dependencies) async
        -> CompanionCommandResult.Reason? {
        do {
            return try await execute(command, execution: deps.dispatch.makeExecution(command), dispatch: deps.dispatch)
        } catch { return .notPermitted }
    }
}
