import CoreDomain
import Foundation

/// A banner reply belongs to its original question. Neither a successor nor a closed native item
/// authorizes converting it into a new ordinary session instruction.
extension CockpitRootView {
    func replyFromNotification(questionID: String, text: String, page: String? = nil) {
        let binding = CockpitQuestionNotificationDelegate.shared.responseBinding
        let source = binding.flatMap { notificationSource($0.sessionID) }
        guard let binding,
              binding.matchesCallback(questionID: questionID, page: page),
              let source,
              let question = currentNotificationQuestion(binding, source: source) else {
            noticeStaleNotification(questionID, binding: binding, source: source)
            return
        }
        if questionCenter.isDelivering(question.id) {
            Task { await holdReply(text, for: question, binding: binding, source: source) }
            return
        }
        Task { await deliverNotificationReply(binding, source: source, text: text) }
    }

    private func deliverNotificationReply(
        _ binding: CockpitQuestionNotificationBinding,
        source: CockpitQuestionNotificationBinding.Source, text: String,
    ) async {
        guard let question = currentNotificationQuestion(binding, source: source) else {
            noticeStaleNotification(binding.questionID, binding: binding, source: source)
            return
        }
        let actionID = UUID()
        let delivered = await deliverQuestionConfirmed(
            question, text: text, recordAsUser: true, actionID: actionID,
            stillCurrent: { currentNotificationQuestion(binding, source: source) != nil },
        )
        if !delivered, !questionCenter.wasAnswered(question), !questionCenter.isDelivering(question.id),
           !noticeCoordinatorAnswered(question, actionID: actionID) {
            Self.noticeUndeliveredReply(project: question.project, sessionID: question.sessionID)
        }
    }

    func chooseFromNotification(questionID: String, number: Int, page: String?) {
        guard let binding = CockpitQuestionNotificationDelegate.shared.responseBinding,
              binding.matchesCallback(questionID: questionID, page: page),
              let source = notificationSource(binding.sessionID),
              let question = currentNotificationQuestion(binding, source: source) else {
            noticeStaleNotification(questionID)
            return
        }
        if case .codexAsync = question.route {
            guard page == nil, number > 0, question.nativeOptions.indices.contains(number - 1)
            else { return openQuestion(question) }
            Task {
                await deliverNotificationReply(binding, source: source, text: question.nativeOptions[number - 1])
            }
            return
        }
        guard let choice = question.choices.first(where: { $0.number == number }), chooseInTerminal(question, choice)
        else { return openQuestion(question) }
    }

    /// A concurrent Mac/iPhone answer is awaited, never typed twice. Only the same still-open
    /// instance and source may offer the held words on its card again after an unsuccessful send.
    private func holdReply(
        _ text: String, for question: CockpitQuestion, binding: CockpitQuestionNotificationBinding,
        source: CockpitQuestionNotificationBinding.Source,
    ) async {
        let deadline = Date().addingTimeInterval(2 * CockpitSessionInputs.answerDeadline)
        while questionCenter.isDelivering(question.id), Date() < deadline {
            try? await Task.sleep(for: .seconds(2))
        }
        guard !questionCenter.wasAnswered(question), !questionCenter.isDelivering(question.id),
              currentNotificationQuestion(binding, source: source) != nil else { return }
        questionCenter.offerUnsent(text, for: question.id)
        Self.noticeUndeliveredReply(project: question.project, sessionID: question.sessionID)
    }

    /// "Änderungen anfordern" on a report banner: the finding goes to the bound lead as the user's
    /// own message; the lead records `changesRequested` itself. Without a bound lead the app opens the
    /// lead's session, where the report waits. Nothing is decided from the banner.
    func requestReportChanges(lead leadID: SessionID, delegation: String, finding: String) {
        let text = finding.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPrimaryWindow, !text.isEmpty else { return }
        guard let link = CockpitWorkerLinks.shared.links.values.first(where: { $0.delegationID == delegation }),
              let projectID = link.projectID,
              let binding = orchestration?.projectLead(for: projectID) else {
            openConnectedSession(leadID)
            CockpitSessionNotices.post(.init(
                kind: .replyFailed, title: String(localized: "Änderungen nicht gesendet", bundle: .main),
                body: String(
                    localized: "Kein gebundener Projektlead; die Session mit dem Report wurde geöffnet.",
                    bundle: .main,
                ),
            ), sessionID: leadID)
            return
        }
        let message = String(localized: "Änderungen am Worker-Report \(delegation): \(text)", bundle: .main)
        Task {
            let outcome = await sendOrQueueProjectLeadMessage(message, binding: binding, requestID: UUID())
            CockpitOrchestrationLog.logger.notice(
                "report change request handed to the lead: \(Self.logLabel(of: outcome), privacy: .public)",
            )
            noticeUnsentReportChanges(outcome, lead: leadID, finding: text)
        }
    }

    /// The hand-over as written-out words: this extension lives beside view bodies, so its log path
    /// must not reflect through `String(describing:)`. Receipt IDs and details stay out of the log.
    private static func logLabel(of outcome: UserInstructionOutcome) -> String {
        switch outcome {
        case .delivered: "delivered"
        case .waitingForFreeInput: "waitingForFreeInput"
        case .awaitingAcceptance: "awaitingAcceptance"
        case .failed: "failed"
        case .deliveryUnclear: "deliveryUnclear"
        }
    }

    /// Nothing is lost silently: a failed or unclear hand-over opens the lead's session and keeps the
    /// finding's text in a banner of its own, so the user can send it there.
    private func noticeUnsentReportChanges(_ outcome: UserInstructionOutcome, lead leadID: SessionID, finding: String) {
        let title: String
        switch outcome {
        case .delivered, .waitingForFreeInput, .awaitingAcceptance:
            return
        case .failed:
            title = String(localized: "Änderungen nicht gesendet", bundle: .main)
        case .deliveryUnclear:
            title = String(localized: "Änderungen: Zustellung unklar", bundle: .main)
        }
        openConnectedSession(leadID)
        CockpitSessionNotices.post(.init(
            kind: .replyFailed, title: title,
            body: String(localized: "Dein Text: \(finding)", bundle: .main),
        ), sessionID: leadID)
    }

    /// "Fortsetzen" on a paused or limit-stopped session: the existing goal resume (Codex and Claude),
    /// else the existing checked restart of a process that is no longer running. Nothing else starts.
    func continueSessionByUser(_ sessionID: SessionID) {
        guard isPrimaryWindow, CockpitSessionNotificationActions.inFlight.insert(sessionID).inserted else { return }
        guard let session = revivedSession(where: { $0.id == sessionID }) else {
            CockpitSessionNotificationActions.inFlight.remove(sessionID)
            noticeSessionEnd(nil, title: String(localized: "Session nicht offen", bundle: .main), body: String(
                localized: "Die Session der Mitteilung ist nicht mehr offen.", bundle: .main,
            ))
            return
        }
        Task {
            defer { CockpitSessionNotificationActions.inFlight.remove(sessionID) }
            do {
                try await continueSession(session)
            } catch {
                noticeSessionEnd(
                    session.id, title: String(localized: "Fortsetzen nicht ausgeführt", bundle: .main),
                    body: error.localizedDescription,
                )
            }
        }
    }

    /// Resumes a paused or limited goal, restarts a process that no longer runs, else says why not.
    private func continueSession(_ session: WorkspaceSession) async throws {
        let title = String(localized: "Bitte mach weiter", bundle: .main)
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
            // A stopped Codex session first tries its goal on the thread (this releases a manual
            // pause); whatever refuses that, like a retained backend, falls to the checked restart.
            // Claude and OpenCode resume through their running process, so they restart directly.
            if !session.isClaudeSession, !session.isOpenCodeSession, await resumePausedGoal(session) {
                return
            }
            retryStoppedSession(for: session)
            noticeSessionEnd(session.id, title: title, body: String(
                localized: "\(session.session) startet mit dem geprüften Startplan neu.", bundle: .main,
            ))
            return
        }
        let goal = try await readSessionGoal(session)
        guard [.paused, .usageLimited].contains(goal.state) else {
            noticeSessionEnd(
                session.id, title: String(localized: "Nichts fortzusetzen", bundle: .main),
                body: String(localized: "\(session.session) läuft; es gibt kein pausiertes Ziel.", bundle: .main),
            )
            return
        }
        try await resumeGoal(goal, of: session)
    }

    /// True when a paused goal of the stopped session was resumed; false sends it to the restart.
    private func resumePausedGoal(_ session: WorkspaceSession) async -> Bool {
        do {
            let goal = try await readSessionGoal(session)
            guard [.paused, .usageLimited].contains(goal.state) else { return false }
            try await resumeGoal(goal, of: session)
            return true
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "continue: goal resume of a stopped session refused, restarting: \(error, privacy: .public)",
            )
            return false
        }
    }

    private func resumeGoal(_ goal: SessionGoalSnapshot, of session: WorkspaceSession) async throws {
        _ = try await applySessionGoal(.resume, draft: "", expected: goal, session: session, stillWanted: { true })
        noticeSessionEnd(session.id, title: String(localized: "Bitte mach weiter", bundle: .main), body: String(
            localized: "\(session.session) setzt an ihrem Ziel fort.", bundle: .main,
        ))
    }

    /// "1 h stumm": only this project's new banners stay away; the questions and tiles remain.
    func silenceProjectNotifications(of sessionID: SessionID) {
        guard let session = allWorkspaceSessions.first(where: { $0.id == sessionID }) else { return }
        CockpitProjectSilence.silence(session.projectID)
        CockpitOrchestrationLog.logger.notice(
            "notifications silenced for one hour in \(session.project, privacy: .public)",
        )
        CockpitSessionNotices.post(.init(
            kind: .silenced, title: String(localized: "\(session.project): 1 h stumm", bundle: .main),
            body: String(
                localized: "Neue Mitteilungen dieses Projekts bleiben eine Stunde aus; die App zeigt sie weiter.",
                bundle: .main,
            ),
        ), sessionID: nil)
    }

    func notificationSource(_ sessionID: SessionID) -> CockpitQuestionNotificationBinding.Source? {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }),
              let runtime = runtimeStore.runtime(for: sessionID), runtime.lifecycle.isRunning,
              runtime.accountID == session.accountID, runtime.threadID == session.threadID,
              let pid = runtime.lifecycle.processIdentifier else { return nil }
        return .init(
            projectID: session.projectID, accountID: session.accountID,
            historyAccountID: session.effectiveHistoryAccountID, threadID: session.threadID,
            runtimeID: ObjectIdentifier(runtime), processIdentifier: pid,
        )
    }

    private func currentNotificationQuestion(
        _ binding: CockpitQuestionNotificationBinding, source: CockpitQuestionNotificationBinding.Source,
    ) -> CockpitQuestion? {
        binding.resolve(
            source: source, current: notificationSource(binding.sessionID), using: questionCenter.question(id:),
        )
    }

    /// Closure grace keeps an old banner for 15s, not its authority to send. No UUID-prefix queue
    /// fallback: a reply to a gone async call cannot be reinterpreted as a new user message.
    private func noticeStaleNotification(
        _ questionID: String, binding: CockpitQuestionNotificationBinding? = nil,
        source: CockpitQuestionNotificationBinding.Source? = nil,
    ) {
        if let closed = questionCenter.closingQuestion(id: questionID), questionCenter.wasAnswered(closed) {
            return
        }
        if let binding, binding.questionID == questionID, let source,
           let closed = binding.resolve(
               source: source, current: notificationSource(binding.sessionID),
               using: questionCenter.closingQuestion(id:),
           ), CockpitAnswerRace.applies(to: closed.route),
           !CockpitAnswerRace.userAnswerGoes(
               askedAt: questionAskedAt(closed),
               coordinatorReached: orchestration?.coordinatorReached[closed.sessionID],
           ) {
            noticeCoordinatorAnswer(closed, text: CockpitAnswerRace.answeredByCoordinatorText)
            return
        }
        CockpitOrchestrationLog.logger.notice("stale or unbound notification reply: no input queued")
        Self.noticeUndeliveredReply(project: nil, sessionID: nil)
    }

    private static func noticeUndeliveredReply(project: String?, sessionID: SessionID?) {
        let body = project.map {
            String(
                localized: "\($0): Die Antwort aus der Mitteilung kam nicht an. Bitte in der Session nachsehen.",
                bundle: .main,
            )
        } ?? String(localized: "Die Session der Mitteilung läuft nicht mehr; die Antwort kam nicht an.", bundle: .main)
        CockpitSessionNotices.post(
            .init(kind: .replyFailed, title: String(localized: "Antwort nicht zugestellt", bundle: .main), body: body),
            sessionID: sessionID,
        )
    }
}
