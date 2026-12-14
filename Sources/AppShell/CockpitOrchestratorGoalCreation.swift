import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// A native read must succeed before a create-only request is submitted. The agent's
    /// create_goal operation also refuses a concurrently created unfinished goal.
    func requestNewCodexGoal(
        _ goal: String, in session: WorkspaceSession,
        additionalStillWanted: (@MainActor () -> Bool)? = nil,
    ) async throws {
        guard let sessionCommands, let threadID = session.threadID,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else {
            throw NativeControlError(String(
                localized: "Natives Goal noch nicht lesbar; kein Zielbefehl gesendet.", bundle: .main,
            ))
        }
        let processID = runtime.lifecycle.processIdentifier
        let stillWanted = {
            (additionalStillWanted?() ?? true)
                && runtimeStore.runtime(for: session.id) === runtime && runtime.lifecycle.isRunning
                && runtime.lifecycle.processIdentifier == processID
                && workspaceSessions.contains {
                    $0.id == session.id && $0.threadID == threadID && $0.accountID == session.accountID
                        && $0.projectID == session.projectID && $0.path == session.path
                        && $0.permissions == session.permissions
                }
        }
        let existing = try await sessionCommands.readThreadGoal(accountID: session.accountID, threadID: threadID)
        guard stillWanted() else { throw SessionInputNotWanted() }
        guard existing == nil else {
            throw NativeControlError(String(
                localized: "Goal vorhanden; für einen neuen Handoff eine neue Sitzung starten.",
                bundle: .main,
            ))
        }
        let request = SessionInputSender.orchestrator.typed(Self.workerFirstMessage("", goal: goal), claude: false)
        try await deliverCodexGoalRequest(request, in: session, stillWanted: stillWanted)
    }

    private func deliverCodexGoalRequest(
        _ request: String, in session: WorkspaceSession, stillWanted: @escaping @MainActor () -> Bool,
    ) async throws {
        let actionID = UUID(), until = Date().addingTimeInterval(CockpitSessionInputs.deadline)
        while true {
            guard stillWanted(), !CockpitGlobalStopPolicy.shared.isStopped, !scopeStopped(session) else {
                throw SessionInputNotWanted()
            }
            let outcome = await deliverCodexTextOverAppServer(
                request, actionID: actionID, to: session, stillWanted: stillWanted,
            )
            switch outcome {
            case let .accepted(turnID):
                let id = session.id.rawValue.uuidString
                CockpitOrchestrationLog.logger.notice(
                    "codex goal over app-server session=\(id, privacy: .public) turn=\(turnID, privacy: .public)",
                )
                return
            case let .deferred(reason):
                // Waits like the typed lane did (`typeWhenFree`), not just a few seconds.
                guard Date() < until else { throw NativeControlError(reason) }
                try await Task.sleep(for: .seconds(2))
            case let .unconfirmed(reason):
                throw NativeControlError(reason)
            case let .fallback(reason):
                noteCodexTypedFallback(
                    context: "new-goal:\(session.id.rawValue.uuidString)", session: session, reason: reason,
                )
                try await typeWhenFree(request, into: session.id, stillWanted: stillWanted)
                return
            }
        }
    }

    /// Delivers Codex/DeepSeek worker briefs, orchestrator/Cockpit texts, reports, scheduled goals
    /// and non-lead user inputs over the app-server (`turn/start` or `turn/steer`).
    func deliverNativeCodexInstructionIfSupported(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> Bool {
        guard !session.isClaudeSession, !session.isOpenCodeSession,
              record.receipt.target.engineIdentifier == "codex", record.receipt.phase == .waiting else {
            return false
        }
        if record.senderIdentifier == SessionInputSender.peer.rawValue,
           ["external-note", "session-note", "lead-handback"].contains(record.receipt.authorizationScope ?? "") {
            return false
        }
        if let reason = codexAppServerFallbackReason(for: record, session: session) {
            await noteCodexNativeTypedFallback(record, session: session, reason: reason)
            return false
        }
        guard let controller = orchestration, let context = await ensureCodexAppServerContext(for: session) else {
            guard !codexBackendExpected(session) else { throw SessionInputNotReady() }
            await noteCodexNativeTypedFallback(record, session: session, reason: Self.noCodexBackendReason)
            return false
        }
        return try await dispatchCodexNativeRecord(record, session: session, controller: controller, context: context)
    }

    private func codexAppServerFallbackReason(
        for record: NativeInstructionRecord, session: WorkspaceSession,
    ) -> String? {
        if record.receipt.launchPlan?.planApproval != nil, session.threadID == nil {
            return "Plan-Modus vor Thread-Erstellung erfordert /plan-Eingabe"
        }
        if record.text.count > Self.codexAppServerMaximumCharacters {
            return "Text überschreitet 32.000 Zeichen für App-Server"
        }
        if Self.isCodexCLICommand(record.text) {
            return Self.cliCommandReason
        }
        if session.threadID?.isEmpty != false {
            return "Session hat noch keine gebundene Thread-ID"
        }
        return orchestration == nil ? "kein Orchestration-Controller verbunden" : nil
    }

    private func dispatchCodexNativeRecord(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
        controller: OrchestrationController, context: OrchestrationSessionContext,
    ) async throws -> Bool {
        let journal = NativeInstructionJournal.shared
        let validate = try codexInstructionAuthorization(record, session: session, context: context)
        try await validate()
        let prepare = nativeJournalPrepareTransport(record, session: session, validate: validate)
        let asUser = record.senderIdentifier == SessionInputSender.user.rawValue
        let hasTask = controller.state.tasks.contains { !$0.isArchived && $0.responsibleSession == context.identity }
        if let reason = try await codexGoalFallbackReason(context, asUser: asUser, hasTask: hasTask) {
            await noteCodexNativeTypedFallback(record, session: session, reason: reason)
            return false
        }
        do {
            let receipt: OrchestrationDeliveryReceipt = if asUser, hasTask {
                try await controller.deliverNativeUserInstruction(
                    record.text, actionID: record.receipt.receiptID, context: context,
                    prepareTransport: prepare, authorize: { try await validate() },
                )
            } else {
                try await controller.deliverNativePeerInstruction(
                    record.text, actionID: record.receipt.receiptID, context: context,
                    prepareTransport: prepare, authorize: { try await validate() },
                )
            }
            guard receipt.hasTurnID, !receipt.turnID.isEmpty else { throw SessionInputNotReady() }
            try await settleAcceptedCodexRecord(record, session: session, turnID: receipt.turnID)
            return true
        } catch let error as OrchestrationError where error == .notManaged || error == .unavailable {
            guard journal.records[record.receipt.intentID]?.receipt.phase == .waiting else { throw error }
            // A busy controller (another delivery owns this thread) waits; only a missing backend types.
            guard error == .unavailable else { throw SessionInputNotReady() }
            await noteCodexNativeTypedFallback(
                record, session: session, reason: "App-Server nicht verfügbar (\(error))",
            )
            return false
        }
    }

    private func settleAcceptedCodexRecord(
        _ record: NativeInstructionRecord, session: WorkspaceSession, turnID: String,
    ) async throws {
        try await NativeInstructionJournal.shared.transition(
            record.receipt.intentID, to: .accepted, detail: "App-Server hat die Nachricht direkt angenommen.",
            observedThreadID: session.threadID, nativeTurnID: turnID,
        )
        if record.receipt.goalRequest != nil {
            await observeNativeGoalInstruction(record.receipt.intentID)
        }
        if let delegation = FirstBriefHolds.delegationID(record) {
            FirstBriefHolds.released(delegation)
        }
    }

    func deliverCodexQueuedInputOverAppServer(
        _ entry: CockpitQueuedInput, to workspaceSession: WorkspaceSession, fallbackReason: inout String?,
    ) async -> Bool {
        let session = workspaceSession.id
        if CockpitPlanStart.pendingCodexPlans.contains(session), workspaceSession.threadID == nil {
            let reason = "Plan-Modus vor Thread-Erstellung erfordert /plan-Eingabe"
            fallbackReason = reason
            noteCodexTypedFallback(
                context: "queued-input:\(entry.id.uuidString)", session: workspaceSession, reason: reason,
            )
            return false
        }
        let payload = entry.sender.typed(entry.text, claude: false)
        switch await deliverCodexTextOverAppServer(
            payload, actionID: entry.id, to: workspaceSession, asUser: entry.sender == .user,
        ) {
        case let .accepted(turnID):
            await settleAcceptedCodexQueuedInput(entry, payload: payload, session: workspaceSession, turnID: turnID)
            return true
        case .deferred:
            CockpitWorkerLinks.shared.lastInputAt[session] = Date()
            return true
        case let .unconfirmed(reason):
            // Never sent again: the entry leaves the queue and its sender hears it is unconfirmed.
            CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session)
            CockpitWorkerLinks.shared.lastInputAt[session] = Date()
            await noteUnconfirmedCodexInput(to: workspaceSession, reason: reason)
            return true
        case let .fallback(reason):
            fallbackReason = reason
            noteCodexTypedFallback(
                context: "queued-input:\(entry.id.uuidString)", session: workspaceSession, reason: reason,
            )
            return false
        }
    }

    private func settleAcceptedCodexQueuedInput(
        _ entry: CockpitQueuedInput, payload: String, session workspaceSession: WorkspaceSession, turnID: String,
    ) async {
        let session = workspaceSession.id
        CockpitPlanStart.pendingCodexPlans.remove(session)
        if ClaudeMigrationReceipts.receipt(for: payload, session: workspaceSession) != nil {
            ClaudeMigrationReceipts.acknowledgeContinuation(payload, for: workspaceSession)
            await orchestration?.noteInChat(
                "\(workspaceSession.project): Codex hat den Fortsetzungsauftrag angenommen. "
                    + "Die Bestätigung der gelesenen Kontextübernahme folgt in der Session.",
                visible: true,
            )
        }
        if entry.sender == .user {
            CockpitInstructionReceipts.noteTyped(entry.text, in: session)
        }
        CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session)
        CockpitWorkerLinks.shared.lastInputAt[session] = Date()
        if entry.sender == .orchestrator {
            let label = SessionDisplayName.label(for: workspaceSession, among: workspaceSessions)
            let msg = String(
                localized: "Nachricht an \(label) über den App-Server zugestellt (Turn \(turnID)).", bundle: .main,
            )
            await orchestration?.noteSessionEvent(
                msg, sessionID: session, sessionTitle: "\(workspaceSession.project) · \(workspaceSession.session)",
                failed: false, reached: true,
            )
        }
    }

    func deliverCodexPendingNote(
        _ note: SessionNoteDesk.Pending, to target: WorkspaceSession,
    ) async -> SessionNoteRouter.Route? {
        guard !target.isClaudeSession, !target.isOpenCodeSession else {
            return await nativeSessionNoteRoute(note, target: target)
        }
        _ = await ensureCodexAppServerContext(for: target)
        if let native = await nativeSessionNoteRoute(note, target: target) {
            return native
        }
        guard note.receipt == nil else {
            guard !codexBackendExpected(target) else { return .later }
            let reason = Self.noCodexBackendReason
            noteCodexTypedFallback(context: "session-note:\(note.id)", session: target, reason: reason)
            return nil
        }
        // Like the typed note router: behind waiting inputs, never beside a running delivery.
        let links = CockpitWorkerLinks.shared
        guard links.inputs[target.id]?.isEmpty ?? true, !links.deliveringInputs.contains(target.id),
              links.awaitingThread[target.id] == nil, !Self.waitsForThread(target) else { return .later }
        links.deliveringInputs.insert(target.id)
        defer { links.deliveringInputs.remove(target.id) }
        let text = SessionInputSender.peer.typed(note.message, claude: false)
        switch await deliverCodexTextOverAppServer(text, to: target) {
        case .accepted: return .native
        case .deferred: return .later
        case .unconfirmed: return .relayed(.unconfirmed)
        case let .fallback(reason):
            noteCodexTypedFallback(context: "session-note:\(note.id)", session: target, reason: reason)
            return nil
        }
    }

    private func noteUnconfirmedCodexInput(to session: WorkspaceSession, reason: String) async {
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        await orchestration?.noteSessionEvent(
            String(
                localized: "Nachricht an \(label) nicht bestätigt: \(reason); kein erneuter Versand.", bundle: .main,
            ),
            sessionID: session.id, sessionTitle: "\(session.project) · \(session.session)", failed: true,
            reached: false,
        )
    }

    func noteTypedRelay(to session: WorkspaceSession, fallbackReason: String? = nil) async {
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let message = fallbackReason.map { reason in
            String(
                localized: "Nachricht an \(label) getippt (Fallback: \(reason)), gekennzeichnet als Orchestrator.",
                bundle: .main,
            )
        } ?? String(localized: "Nachricht an \(label) eingegeben, gekennzeichnet als Orchestrator.", bundle: .main)
        await orchestration?.noteSessionEvent(
            message, sessionID: session.id, sessionTitle: "\(session.project) · \(session.session)", failed: false,
            reached: true,
        )
    }
}
