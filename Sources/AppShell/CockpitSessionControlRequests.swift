import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// `cockpit_session_answer` and `cockpit_project_stop_release`, taken with the other control requests.
extension CockpitRootView {
    /// Returns whether a request was seen (`runRuntimeSwitchRequests`).
    @discardableResult
    func runDialogAnswerRequests(_ inbox: DelegationInbox) async -> Bool {
        let requests = await Task.detached(priority: .utility) { inbox.pendingDialogAnswerRequests() }.value
        for request in requests {
            guard !defersDialogAnswer(request), !bulkRuntimeSessions.isEmpty, await Task.detached(
                priority: .utility,
                operation: {
                    (try? inbox.claimDialogAnswerRequest(request)) == true
                },
            ).value else { continue }
            let outcome = await takeDialogAnswer(request)
            DialogAnswerConfirmation.deferredQuestions[request.id] = nil
            if outcome.applied {
                if let uuid = UUID(uuidString: request.session) {
                    let sid = SessionID(rawValue: uuid)
                    if let resolved = openDialogQuestion(sid) ?? openTextChoiceQuestion(sid) {
                        questionCenter.resolve(resolved)
                    }
                }
                await publishInboxDecisions()
                CockpitInboxWake.shared.signal()
            }
            let reason = outcome.reason ?? ""
            CockpitOrchestrationLog.logger.notice(
                "dialog answer \(request.id, privacy: .public) option \(request.option): \(outcome.applied) \(reason)",
            )
            let open = outcome.applied ? nil : UUID(uuidString: request.session).flatMap {
                openDialogReceiptSummary(SessionID(rawValue: $0)) ?? textChoiceSummary(SessionID(rawValue: $0))
            }
            await persistRuntimeControlResult(
                .init(
                    requestID: request.id, applied: outcome.applied ? 1 : 0, total: 1, lines: [outcome.line],
                    phase: outcome.applied ? nil : .blocked, reason: outcome.applied ? nil : outcome.reason,
                    dialog: open,
                ),
                inbox: inbox,
            )
        }
        return !requests.isEmpty
    }

    /// How long a request waits unclaimed for a tile to recognize its dialog again (TC#40).
    static let dialogRecognitionGrace: TimeInterval = 90

    /// Right after a reattach the inbox already offers a tile's question while the tile does not show
    /// its dialog yet: the request stays unclaimed (nothing pressed, nothing recorded) and is taken on a
    /// later pass, instead of failing at once with `dialog_not_answered` (TC#40).
    private func defersDialogAnswer(_ request: SessionDialogAnswerRequest, now: Date = Date()) -> Bool {
        guard let uuid = UUID(uuidString: request.session),
              let session = windowRegistry.hotSession(for: SessionID(rawValue: uuid)) else { return false }
        let recognized = (openDialogQuestion(session.id) != nil && openDialogToken(session.id) != nil)
            || visibleClaudeDialog(session) != nil || openPermissionDialog(session) != nil
            || openTextChoiceQuestion(session.id) != nil
        let listed = questionCenter.desk.filter { $0.sessionID == session.id }
        let defers = Self.defersDialogAnswer(
            age: now.timeIntervalSince(request.createdAt), recognized: recognized, questionListed: !listed.isEmpty,
        )
        // Without a dialog id only what was open when first put off may take it later (TC#220).
        if defers, request.dialog == nil, DialogAnswerConfirmation.deferredQuestions[request.id] == nil {
            DialogAnswerConfirmation.deferredQuestions[request.id] = Set(listed.map(Self.deferralKey))
        }
        return defers
    }

    static func defersDialogAnswer(age: TimeInterval, recognized: Bool, questionListed: Bool) -> Bool {
        !recognized && questionListed && age < dialogRecognitionGrace
    }

    /// The iPhone's choice path: the option is pressed only while the tile still shows the dialog the
    /// request names (question instance, page, session binding) and offers the option. A request
    /// without a dialog id answers the one dialog open when the app takes it.
    /// The gate decides before anything is pressed. The usage-limit menu and a permission dialog only the
    /// terminal still holds are never answered; Claude's plan approval takes its own path (`answerPlanApproval`).
    /// A hook-held Claude permission takes its own path (lead of the tile's project, orchestrator, allowed
    /// external agent; logged). Otherwise a tile answers its own dialogs and, as a worker's lead or its
    /// project's lead, that worker's question (#76); the orchestrator answers none.
    private func takeDialogAnswer(_ request: SessionDialogAnswerRequest) async -> DialogAnswerOutcome {
        let admission = Result { try CockpitControlGate.admit(request) }
        if let uuid = UUID(uuidString: request.session),
           let session = windowRegistry.hotSession(for: SessionID(rawValue: uuid)) {
            if let refusal = usageLimitMenuRefusal(session) {
                return refusal
            }
            if request.options != nil, openPermissionDialog(session) != nil || openPlanApproval(session) != nil {
                return .init(applied: false, line: Self.optionListRefusal)
            }
            if let permission = openPermissionDialog(session) {
                return await answerPermission(
                    permission, request: request, session: session, admission: admission.map { _ in },
                )
            }
            if let plan = openPlanApproval(session) {
                return await answerPlanApproval(plan, request: request, session: session, admission: admission)
            }
            if let refusal = terminalPermissionRefusal(session) {
                return refusal
            }
        }
        do {
            // A worker's own question form is also its lead's to answer, never its approvals (#76).
            if let tile = try admission.get().tile, UUID(uuidString: request.session) != tile.rawValue,
               let refusal = foreignDialogAnswerRefusal(caller: tile, request: request) {
                return .init(applied: false, line: refusal)
            }
        } catch {
            return .init(applied: false, line: error.localizedDescription)
        }
        if case .app = request.origin {
            return .init(applied: false, line: String(
                localized: "Der Orchestrator beantwortet per API nur Berechtigungsdialoge; nichts gewählt.",
                bundle: .main,
            ))
        }
        return await answerDialog(request)
    }

    /// `done` only once the CLI shows it took the answer (TC#63: a key written into a tile whose CLI
    /// never read it was reported as chosen; the transcript kept the open call for another 90 minutes).
    func answerDialog(_ request: SessionDialogAnswerRequest) async -> DialogAnswerOutcome {
        guard let uuid = UUID(uuidString: request.session),
              let session = windowRegistry.hotSession(for: SessionID(rawValue: uuid)) else {
            return .init(applied: false, line: String(
                localized: "Keine offene oder laufende Kachel \(request.session).", bundle: .main,
            ))
        }
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let summary = SessionGoalInputHold.describe(openDialogSummary(session.id))
        let recognized = openDialogQuestion(session.id)
        let token = recognized == nil ? nil : openDialogToken(session.id)
        guard let question = recognized.flatMap({ token == nil ? nil : $0 }) ?? visibleClaudeDialog(session) else {
            // A decision listed in the session's own words, which the inbox offers as options (TC#147).
            if let typed = openTextChoiceQuestion(session.id) {
                // A list of options is no answer to it (TC#207): nothing is chosen.
                guard request.options == nil else { return .init(applied: false, line: Self.optionListRefusal) }
                if let refusal = deferralRefusal(request, question: typed, label: label, summary: summary) {
                    return refusal
                }
                return await answerTextChoice(typed, request: request, label: label)
            }
            return .init(applied: false, line: String(
                localized: "\(label): keine eindeutige offene Auswahlfrage.", bundle: .main,
            ))
        }
        // A dialog only the screen and transcript show has no receipt id; a request naming one waits for it.
        guard CockpitSessionDialogIdentity.admits(expected: request.dialog, current: token ?? "") else {
            return .init(applied: false, line: Self.closedDialog(
                label, named: request.dialog ?? "", open: token ?? "–", summary: summary,
            ))
        }
        // Without an id, a question asked while the request was put off is not the one it meant (TC#220).
        if let refusal = deferralRefusal(request, question: question, label: label, summary: summary) {
            return refusal
        }
        // A list answers a dialog of several open questions at once (TC#207).
        if request.options != nil {
            return await answerWholeDialog(question, request: request, token: token, label: label, summary: summary)
        }
        return await pressConfirmed(question, request: request, token: token, label: label, summary: summary)
    }

    /// Presses the option once and waits until the CLI shows it took it.
    private func pressConfirmed(
        _ question: CockpitQuestion, request: SessionDialogAnswerRequest, token: String?, label: String,
        summary: String,
    ) async -> DialogAnswerOutcome {
        // A retry while the CLI may still read the first key, or words another way may have typed, would
        // answer twice (into the next dialog): the same lock as every answer way (TC#220).
        if answerLocked(question) {
            return .init(applied: false, line: String(
                localized: "\(label): Option \(request.option) gesendet, CLI nicht bestätigt: \(summary)",
                bundle: .main,
            ), reason: "dialog_answer_pending")
        }
        guard let pressed = await chooseDialogOption(question, option: request.option, token: token) else {
            return .init(applied: false, line: missingOption(label, request.option, summary))
        }
        guard pressed else {
            return .init(applied: false, line: String(
                localized: "\(label): Auswahl geändert, nichts gewählt: \(summary)", bundle: .main,
            ))
        }
        let confirmed = Self.answersOnScreen(question) ? await confirmDialogAnswer(question, token: token) : true
        guard confirmed else {
            // The key went out: only now may the CLI read it late.
            lockAnswer(question)
            return .init(applied: false, line: String(
                localized: "\(label): Option \(request.option) gesendet, CLI nicht bestätigt: \(summary)",
                bundle: .main,
            ), reason: "dialog_answer_unconfirmed")
        }
        return .init(applied: true, line: String(
            localized: "\(label): Option \(request.option) gewählt.", bundle: .main,
        ))
    }

    /// nil: the dialog has no such option. Otherwise whether the answer went out.
    private func chooseDialogOption(_ question: CockpitQuestion, option: Int, token: String?) async -> Bool? {
        let stillCurrent: @MainActor () -> Bool = { openDialogToken(question.sessionID) == token }
        if case .codexAsync = question.route {
            guard question.nativeOptions.indices.contains(option - 1) else { return nil }
            return await CockpitUserChannel.answeringAsAgent(question.sessionID) {
                await deliverQuestionConfirmed(
                    // An explicit, identity-bound answer authorizes the native user reply path.
                    question, text: question.nativeOptions[option - 1], recordAsUser: true,
                    stillCurrent: stillCurrent,
                )
            }
        }
        if question.choices.isEmpty {
            // A Claude API console question takes the option number through its own reply path.
            return await deliverQuestionConfirmed(
                question, text: String(option), recordAsUser: false, stillCurrent: stillCurrent,
            )
        }
        guard let choice = question.choices.first(where: { $0.number == option }) else { return nil }
        let pressed = pressInClippedDialog(question, choice) ?? pressInTerminal(question, choice)
        if pressed {
            refreshQuestionsSoon()
        }
        return pressed
    }

    static func closedDialog(_ label: String, named: String, open: String, summary: String) -> String {
        String(
            localized: "\(label): Dialog \(named) ist nicht mehr offen, nichts gewählt. Offen ist \(open): \(summary)",
            bundle: .main,
        )
    }

    func missingOption(_ label: String, _ option: Int, _ summary: String) -> String {
        String(localized: "\(label): Option \(option) gibt es nicht: \(summary)", bundle: .main)
    }

    /// Returns whether a request was seen (`runRuntimeSwitchRequests`).
    @discardableResult
    func runProjectStopReleaseRequests(_ inbox: DelegationInbox) async -> Bool {
        let requests = await Task.detached(priority: .utility) { inbox.pendingProjectStopReleaseRequests() }.value
        for request in requests where isPrimaryWindow {
            guard await Task.detached(priority: .utility, operation: {
                (try? inbox.claimProjectStopReleaseRequest(request)) == true
            }).value else { continue }
            let (applied, line) = releaseProjectStop(request)
            let agent = request.agent
            CockpitOrchestrationLog.logger.notice(
                "project stop release \(request.id, privacy: .public) by \(agent, privacy: .public): \(applied)",
            )
            if applied {
                await orchestration?.noteInChat(String(
                    localized: "**Projektstopp per API aufgehoben** · \(request.agent): \(line)", bundle: .main,
                ), visible: true)
            }
            await persistRuntimeControlResult(
                .init(requestID: request.id, applied: applied ? 1 : 0, total: 1, lines: [line]), inbox: inbox,
            )
        }
        return !requests.isEmpty
    }

    /// The project's "Fortsetzen": stopped tiles stay latched and nothing starts by itself.
    private func releaseProjectStop(_ request: ProjectStopReleaseRequest) -> (Bool, String) {
        // The helper checked the setting when it wrote the request; the user may have revoked it since.
        guard ExternalAgentControlSetting.isOn else {
            return (false, String(localized: "Externe Steuerung ist aus; Projektstopp bleibt.", bundle: .main))
        }
        guard let project = Self.stopReleaseProject(request.project, in: projectController.listedProjects) else {
            return (false, String(localized: "Kein registriertes Projekt \(request.project).", bundle: .main))
        }
        guard CockpitScopeStopLatch.shared.isStopped(project: project.id) else {
            return (false, String(localized: "\(project.name) ist nicht gestoppt.", bundle: .main))
        }
        do {
            let stopped = scopeStopSessions(.project(project.id))
            try CockpitScopeStopLatch.shared.releaseProject(project.id, retaining: stopped)
        } catch {
            return (false, "\(project.name): \(error.localizedDescription)")
        }
        return (true, String(
            localized: "\(project.name): Projektstopp aufgehoben; gestoppte Sessions bleiben gestoppt.",
            bundle: .main,
        ))
    }

    static func stopReleaseProject(_ reference: String, in projects: [PersistedProject]) -> PersistedProject? {
        if let id = UUID(uuidString: reference) {
            return projects.first { $0.id.rawValue == id }
        }
        return externalDelegationProject(reference, in: projects)
    }
}
