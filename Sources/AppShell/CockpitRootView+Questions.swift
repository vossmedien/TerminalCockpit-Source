import AppKit
import CoreDomain
import Foundation
import UserNotifications

@MainActor
enum CockpitQuestionLoop {
    static var isRunning = false
    /// Only the primary window owns the process-wide reads and notification delivery.  A later
    /// primary window replaces a retired owner, so project navigation never has to restart them.
    private(set) static var ownerWindowID: UUID?
    static let interval: Duration = .seconds(5)
    static var lastReconnect = Date.distantPast
    /// When each session's current question was first seen: the instance the settle, the coordinator
    /// routing and Jev's verdicts refer to.
    static var waitingSince: [SessionID: Date] = [:]
    /// The coordinator's questions that gave way to the session's own question the user already had.
    static var yieldedQuestions = Set<String>()
    static var inFlight = Set<String>()
    /// When each running slot started and when its stall was last logged.
    static var started: [String: Date] = [:]
    static var stallLogged: [String: Date] = [:]
    /// The running task of each slot, so a permanently hung await can be cancelled and replaced.
    static var tasks: [String: Task<Void, Never>] = [:]
    /// Identifies the current owner of a slot; a cancelled predecessor must not clear its successor.
    static var runIDs: [String: UUID] = [:]
    static let stallThreshold: TimeInterval = 60
    /// A slot that never returns silently stops what it feeds. After this hard ceiling the stale
    /// task is cancelled and the slot starts fresh; the stall is logged as an operational error.
    static let abandonAfter: TimeInterval = 300

    static func shouldAbandon(startedAt: Date, now: Date, after: TimeInterval = abandonAfter) -> Bool {
        now.timeIntervalSince(startedAt) >= after
    }

    /// Claims the shared loop for the current primary window. Reclaiming from a former primary is
    /// intentional: its next loop condition exits without clearing this newer ownership.
    static func claim(owner windowID: UUID) -> Bool {
        guard ownerWindowID != windowID else { return false }
        ownerWindowID = windowID
        isRunning = true
        return true
    }

    static func owns(_ windowID: UUID) -> Bool {
        ownerWindowID == windowID
    }

    static func release(owner windowID: UUID) {
        guard ownerWindowID == windowID else { return }
        ownerWindowID = nil
        isRunning = false
    }

    /// `defersToInteraction`: periodic upkeep that may wait for a pause in scrolling
    /// (`CockpitInteractionQuiet`); typing, delivery and user-requested work never wait.
    /// Returns false when a live run still holds the slot and this one was skipped.
    @discardableResult
    static func runDetached(
        _ name: String, now: Date = Date(), defersToInteraction: Bool = false,
        _ work: @escaping @MainActor () async -> Void,
    ) -> Bool {
        MainActorLag.shared.startIfNeeded()
        guard admit(name, now: now) else { return false }
        _ = CockpitStallDiagnostics.questionSlotRuns.counted(name)
        started[name] = now
        // A child task of an earlier run may have named a step after that run finished.
        CockpitLoopSlotWatchdog.finished(name)
        let runID = UUID()
        runIDs[name] = runID
        let task = Task { @MainActor in
            if defersToInteraction {
                CockpitInteractionQuiet.installIfNeeded()
                await CockpitInteractionQuiet.quietTurn()
            }
            let begin = ContinuousClock.now
            await CockpitLoopSlotWatchdog.$slot.withValue(name) { await work() }
            guard runIDs[name] == runID else { return }
            slotFinished(name, duration: begin.duration(to: .now))
            if stallLogged.removeValue(forKey: name) != nil, let since = started[name] {
                let seconds = Int(Date().timeIntervalSince(since))
                CockpitOrchestrationLog.logger.notice("loop slot \(name, privacy: .public) finished after \(seconds)s")
            }
            CockpitLoopSlotWatchdog.finished(name)
            inFlight.remove(name)
            started[name] = nil
            tasks[name] = nil
        }
        tasks[name] = task
        return true
    }

    /// True when the slot is free or its hung predecessor was abandoned; false while a live run holds it.
    private static func admit(_ name: String, now: Date) -> Bool {
        if inFlight.insert(name).inserted {
            return true
        }
        guard let since = started[name], shouldAbandon(slot: name, startedAt: since, now: now) else {
            logStall(name, now: now)
            return false
        }
        tasks[name]?.cancel()
        tasks[name] = nil
        runIDs[name] = nil
        inFlight.remove(name)
        started[name] = nil
        CockpitLoopSlotWatchdog.finished(name)
        let seconds = Int(now.timeIntervalSince(since))
        CockpitOrchestrationLog.logger.error(
            "loop slot \(name, privacy: .public) abandoned after \(seconds)s; starting a fresh run",
        )
        _ = inFlight.insert(name)
        return true
    }

    private static func logStall(_ name: String, now: Date) {
        guard let since = started[name], now.timeIntervalSince(since) >= stallThreshold,
              now.timeIntervalSince(stallLogged[name] ?? .distantPast) >= stallThreshold else { return }
        stallLogged[name] = now
        let message = CockpitLoopSlotWatchdog.stallMessage(
            slot: name, startedAt: since, now: now, lag: MainActorLag.shared.reading(now: now),
        )
        CockpitOrchestrationLog.logger.error("\(message, privacy: .public)")
    }
}

extension CockpitRootView {
    /// Questions reach the user as popup, notification and iPhone alert: a supervised session's after a
    /// short settle, while the coordinator already has it (`CockpitQuestionGate`).
    func runQuestionLoop() async {
        let owner = currentWindowID
        guard isPrimaryWindow, CockpitQuestionLoop.claim(owner: owner) else { return }
        defer { CockpitQuestionLoop.release(owner: owner) }
        CockpitOrchestrationLog.logger.notice("question loop started")
        installOrchestratorMentions()
        Task { await recoverOpenMentions() }
        installJev()
        installOrchestratorActions()
        installAnswerRace()
        installAsyncQuestionReplies()
        CockpitTurnContinuation.beforeTermination = { recordActiveTurns() }
        questionCenter.prepareNotifications()
        installQuestionNotificationBindings()
        questionCenter.lastInput = { sessionInputAt($0) }
        questionCenter.canOwe = { tellsUserTurns($0) }
        questionCenter.userTurn = { userAnsweredAt($0) }
        installQuestionNotificationDelegate()
        var tick = 0
        // Abfrageschleife: Herzschlag der Question-Loop, 1 Wakeup je 5 s ab Taktbeginn; Fragen, Freigaben, Zustellung,
        // Stopp und Startanhalt laufen jeden Takt, andere Slots nur mit Lease, Facts-/Inbox-Änderung oder nach dem
        // 60-s-Netz, danach mindestens 4× ihre Laufzeit Pause (TC#81). Grenze: eine Frage nach höchstens einem Takt.
        while !Task.isCancelled, !CockpitRunningSessionMemory.isTerminating, CockpitQuestionLoop.owns(owner) {
            let tickStart = ContinuousClock.now
            await CockpitInteractionQuiet.untilQuiet()
            await runQuestionPass()
            await CockpitInteractionQuiet.quietTurn()
            // Facts-driven (plan F3 step 5): finished work shows in the facts or their lifecycle key; the 15 s
            // net covers the facts' time windows, which raise no revision. The launch hold is not touched.
            if factsSlotDue("finished-work", active: false, net: 15) {
                noteFinishedWork()
                markFactsSlot("finished-work")
            }
            await CockpitInteractionQuiet.quietTurn()
            await runPeriodicMaintenance(tick: tick)
            if orchestration?.reconnectRequested == true, orchestration?.isEvaluating == false,
               !recoveryDecisionGate.holdsAutomaticWork,
               Date().timeIntervalSince(CockpitQuestionLoop.lastReconnect) > 30 {
                CockpitQuestionLoop.lastReconnect = Date()
                await resumeOrchestration()
            }
            tick += 1
            try? await Task.sleep(until: CockpitQuestionLoop.nextTick(after: tickStart), clock: .continuous)
        }
    }

    private func installQuestionNotificationDelegate() {
        let delegate = CockpitQuestionNotificationDelegate.shared
        UNUserNotificationCenter.current().delegate = delegate
        delegate.reply = { id, text, page in
            replyFromNotification(questionID: id, text: text, page: page)
        }
        delegate.choose = { id, number, page in
            chooseFromNotification(questionID: id, number: number, page: page)
        }
        delegate.open = { id in
            guard let question = questionCenter.questionForBanner(id) else { return }
            openQuestion(question)
        }
        delegate.openSession = openConnectedSession
        delegate.switchLimitedAccount = { id in
            Task { await acceptLimitSwitchOffer(id) }
        }
        delegate.endSession = { kind, session, date in endSessionByUser(kind, sessionID: session, notifiedAt: date) }
    }

    /// Terminal approvals always reach the user at once (the coordinator cannot answer them); a
    /// session waiting for input does so at once without supervision, otherwise after the settle,
    /// with the coordinator asked from the first read on.
    func waitingQuestion(for session: WorkspaceSession, supervised: Bool, now: Date) -> CockpitQuestion? {
        let catalogStatus = session.threadKey.flatMap { sessionCatalogController.reference(for: $0)?.status }
        let terminalQuestion = CodexScreenActivity.shared.waiting[session.id]
        let occurrence = CockpitNativeQuestions.entry(
            for: session, runtime: runtimeStore.runtime(for: session.id), now: now,
        )?.snapshot.pending
        // A current native request also proves waiting: an unsupervised catalog can still say
        // notLoaded/active, and a hidden terminal need not expose the question on its screen.
        let status = occurrence?.status.rawValue ?? (terminalQuestion != nil ? "waitingOnUserInput"
            : orchestration?.nativeThreadStatuses[session.id] ?? catalogStatus.map { "\($0)" } ?? "")
        let isApproval = status == "waitingOnApproval"
        guard isApproval || status == "waitingOnUserInput",
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        else {
            CockpitQuestionLoop.waitingSince[session.id] = nil
            return nil
        }
        // The words do not tell a Codex session's instances apart: its context switches between the
        // screen and the last message. A message that reached it does.
        let since = CockpitQuestionInstance.since(
            session.id, asking: nil, now: now, reachedAfter: messageReached(session),
        )
        let context = terminalQuestion ?? orchestration?.nativeLastMessages[session.id]
        guard isApproval || !supervised
            || supervisedQuestionShows(session, question: context ?? "", since: since, now: now)
        else { return nil }
        let headline = isApproval
            ? String(localized: "Wartet auf eine Freigabe im Terminal.", bundle: .main)
            : String(localized: "Wartet auf deine Eingabe.", bundle: .main)
        var question = CockpitQuestion(
            sessionID: session.id, project: session.project,
            question: [headline, context].compactMap(\.self).joined(separator: "\n\n"),
            route: isApproval ? .openOnly : .terminal,
        )
        question.askedAt = isApproval ? nil : since
        question.origin = isApproval ? .codexApproval : .codexInput
        // One turn can contain several questions. Only a native item/callback identity may
        // persist an Ignore; a waiting turn alone must leave this question visible.
        if let occurrence, occurrence.status.rawValue == status {
            question.occurrenceID = occurrence.occurrenceID
        } else if let occurrence = orchestration?.nativeQuestionOccurrences[session.id],
                  occurrence.status == status,
                  occurrence.identity.accountID == session.accountID,
                  occurrence.identity.threadID == session.threadID {
            question.occurrenceID = occurrence.occurrenceID
        }
        return question
    }

    /// The user's answer: delivered and recorded as the outcome of Jev's verdicts on the question.
    func answerQuestion(_ question: CockpitQuestion, text: String) {
        Task {
            let actionID = UUID()
            if await !deliverQuestionConfirmed(question, text: text, recordAsUser: true, actionID: actionID) {
                noticeCoordinatorAnswered(question, actionID: actionID)
            }
        }
    }

    /// Delivers an answer without recording it as the user's; YOLO answers through this.
    func deliverAnswer(_ question: CockpitQuestion, text: String) {
        Task { _ = await deliverQuestionConfirmed(question, text: text, recordAsUser: false) }
    }

    /// Every request on the board comes through the same answer, snooze and delivery rules.
    var orchestrationRequests: OrchestrationRequests {
        OrchestrationRequests(
            questions: questionCenter.questions,
            answer: answerQuestion, open: openQuestion, choose: chooseInTerminal,
        )
    }

    func openQuestion(_ question: CockpitQuestion) {
        guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }) else { return }
        NSApp.activate()
        showsOrchestrationDashboard = false
        focus(session)
    }

    /// A coordinator paused by a lost connection or a failed check tries again every few
    /// minutes; a pause the user chose is left alone.
    func resumeAutomaticallyPausedOrchestration() async {
        let exists = orchestration != nil
        let paused = orchestration?.isPaused == true
        let enabled = orchestration?.state.settings.enabled == true
        let byUser = CockpitRunningSessionMemory.isOrchestrationPausedByUser
        let state = "exists \(exists) paused \(paused) enabled \(enabled) byUser \(byUser)"
        CockpitOrchestrationLog.logger.notice("resume check: \(state, privacy: .public)")
        guard !recoveryDecisionGate.holdsAutomaticWork,
              let orchestration, orchestration.isPaused, orchestration.state.settings.enabled,
              !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
              await orchestration.automaticResumeAllowed()
        else { return }
        CockpitOrchestrationLog.logger.notice("automatic resume of the paused coordinator")
        // Every bulk switch pauses it: one lead's switch woke 31 tiles this way (1.11.2026, 10:22:37).
        await resumeOrchestration(stillWanted: { true }, restoreInactiveSelections: false)
    }
}
