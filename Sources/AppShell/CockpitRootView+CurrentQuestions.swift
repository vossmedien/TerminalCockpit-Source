import CoreDomain
import Foundation
import OrchestrationFeature

/// Where a session's questions show. Its own question in its terminal that the user already has (card,
/// banner, iPhone alert) keeps its place: the coordinator's escalation of it, or the question the
/// session's reply to a Cockpit message ended on, only took them away and rang again minutes later
/// (30.09.2026). Such a question yields for good: answered in the tile, the session's question closes,
/// and the escalation of it is moot. While the user does not have the session's question yet, the
/// coordinator's question shows instead, as before.
enum CockpitQuestionPlaces {
    /// One session's own question (terminal, dialog) and the selection on its screen.
    struct Own {
        let sessionID: SessionID
        let question: CockpitQuestion?
        let selection: CockpitQuestion?
    }

    /// `raised` are the coordinator's questions, `others` delegations and goal waits, which take the
    /// session; `shown` says whether the user already has a question (by ID). `yielded` keeps the raised
    /// questions that gave way from one read to the next.
    static func merge(
        raised: [CockpitQuestion], others: [CockpitQuestion], own: [Own], yielded: inout Set<String>,
        native: [CockpitQuestion] = [],
        shown: (String) -> Bool,
    ) -> [CockpitQuestion] {
        // A canonical native route retains the question; its matching inferred escalation stays yielded.
        yielded.formUnion(raised.filter { question in
            native.contains { CockpitNativeQuestionPriority.replaces(question, with: $0) }
        }.map(key))
        let active = raised.filter { !yielded.contains(key($0)) }
        var escalated = Set((active + others).map(\.sessionID))
        var kept = Set<SessionID>()
        var result: [CockpitQuestion] = []
        for session in own {
            if let question = session.question, !escalated.contains(session.sessionID) {
                result.append(question)
            } else if let question = session.question, question.route == .terminal, shown(question.id) {
                escalated.remove(session.sessionID)
                kept.insert(session.sessionID)
                result.append(question)
            } else if let selection = session.selection {
                // A selection on screen needs the terminal; a question about the same session must not hide it.
                result.append(selection)
            }
        }
        yielded = yielded.intersection(raised.map(key)).union(active.filter { kept.contains($0.sessionID) }.map(key))
        return active.filter { escalated.contains($0.sessionID) } + others + result
    }

    /// One raised question: the coordinator asking the same words again later is another one.
    private static func key(_ question: CockpitQuestion) -> String {
        question.id + "|" + String(question.askedAt?.timeIntervalSince1970 ?? 0)
    }
}

/// The questions of the moment, before YOLO and the question center. A supervised session's own
/// question shows after the settle while the coordinator already has it.
extension CockpitRootView {
    func currentQuestions(now: Date = Date()) -> [CockpitQuestion] {
        var raised: [CockpitQuestion] = []
        var supervised = Set<SessionID>()
        let coordinating = orchestration.map { $0.state.settings.enabled && !$0.isPaused } ?? false
        if let orchestration, coordinating {
            supervised.formUnion(orchestration.state.settings.selectedSessions.map(\.sessionID))
            raised = orchestration.openUserQuestions.filter {
                isCurrentRaisedQuestion($0) && !answeredInSession($0)
            }.map { open in
                var question = CockpitQuestion(
                    sessionID: open.sessionID, project: projectTitle(open.sessionID),
                    question: open.question, route: .orchestration(open.taskID),
                )
                question.askedAt = open.askedAt
                return question
            }
        }
        let others = (delegationQuestions + goalWaitQuestions).filter { isLiveQuestionSession($0.sessionID) }
        let taken = Set(others.map(\.sessionID))
        let own = workspaceSessions.filter { isLiveQuestionSession($0.id) }.map { session in
            CockpitQuestionPlaces.Own(
                sessionID: session.id,
                question: taken.contains(session.id)
                    ? nil : ownQuestion(session, supervised: supervised.contains(session.id), now: now),
                selection: ownSelection(session, now: now),
            )
        }
        if coordinating {
            routeReplyQuestions(now: now)
        }
        let native = nativeAsyncQuestions(now: now)
        let merged = CockpitQuestionPlaces.merge(
            raised: raised, others: others, own: own, yielded: &CockpitQuestionLoop.yieldedQuestions,
            native: native,
        ) { questionCenter.question(id: $0) != nil }
        let projected = CockpitNativeQuestionPriority.merge(
            derived: withoutTerminalPermissionKeys(withTerminalChoices(merged)), native: native,
        )
        let failures = delegationFailureQuestions(now: now).filter { isLiveQuestionSession($0.sessionID) }
        return (projected + failures).map(namingChat).map(withSuggestedAnswers)
    }

    private func ownQuestion(_ session: WorkspaceSession, supervised: Bool, now: Date) -> CockpitQuestion? {
        session.isClaudeSession
            ? claudeQuestion(for: session, supervised: supervised, now: now)
            : waitingQuestion(for: session, supervised: supervised, now: now)
    }

    /// A raised question is old once the exact session confirms a later turn: a reply question anyone's
    /// that reached the tile, an escalation the user's own, wherever it was typed. The escalation waited
    /// for the coordinator's next round instead, also while the tile was out of view
    /// (shopifyplaylistenhancer, 13.10.2026: answered in the session 10:47, card and iPhone alert until 10:55).
    func answeredInSession(_ open: OrchestrationUserQuestion) -> Bool {
        guard let runtime = runtimeStore.runtime(for: open.sessionID) else { return false }
        if ClaudeSessionSupport.isClaude(runtime.accountID) {
            let monitor = ClaudeActivityMonitor.shared
            let turn = open.isReply ? monitor.latestUserTurn[open.sessionID] : monitor.userTurns[open.sessionID]
            return turn.map { $0 > open.askedAt } ?? false
        }
        guard let snapshot = orchestration?.liveSnapshots[open.sessionID],
              snapshot.identity.accountID == runtime.accountID, snapshot.identity.threadID == runtime.threadID
        else { return false }
        return snapshot.lastUserTurnAt.map { $0 > open.askedAt } ?? false
    }

    /// The question a session's reply to a Cockpit message ended on goes to the coordinator at once too,
    /// once per reply. A Claude tile's question read from its terminal was handed over with that read.
    private func routeReplyQuestions(now: Date = Date()) {
        guard let orchestration else { return }
        for reply in orchestration.responseQuestions(now: now, grace: 0)
            where now.timeIntervalSince(reply.askedAt) < CockpitQuestionGate.coordinatorTurn
            && CockpitQuestionLoop.waitingSince[reply.sessionID] == nil
            && isCurrentRaisedQuestion(reply) && !answeredInSession(reply) {
            routeToCoordinator(reply.sessionID, since: reply.askedAt)
        }
    }

    /// A held blocked Goal's resume picker stays in its tile without a card (BlockedGoalHold); so does
    /// a usage-limit menu, which the limit status and switch handle (rosenhof and dawous leads rang
    /// "braucht dich" for it five times on 26.10.2026). The prompt above the list does not show the
    /// menu's options, and the transcript no longer reports a limit after its reset, so a Claude tile's
    /// screen rows decide as well (C8035840 and D6604AE9 asked the user from 02:00 on 21.11.2026).
    private func ownSelection(_ session: WorkspaceSession, now: Date) -> CockpitQuestion? {
        CodexScreenActivity.shared.settledSelection(session.id, now: now).flatMap {
            holdsBlockedGoalPicker(session)
                || Self.isLimitMenu($0, limited: isLimitedSession(session), screen: limitMenuScreen(session))
                ? nil : screenSelectionQuestion(session, prompt: $0)
        }
    }

    nonisolated static func isLimitMenu(_ prompt: String, limited: Bool, screen: String = "") -> Bool {
        limited || IndependentHandoffContext.isQuotaChoice(prompt)
            || prompt.split(separator: "\n").contains { IndependentHandoffContext.isQuotaChoice(String($0)) }
            || ClaudeUsageLimitMenu.isShown(on: screen)
    }

    private func limitMenuScreen(_ session: WorkspaceSession) -> String {
        session.isClaudeSession ? runtimeStore.runtime(for: session.id)?.lifecycle.liveScreenText ?? "" : ""
    }

    private func isLimitedSession(_ session: WorkspaceSession) -> Bool {
        session.isClaudeSession
            ? ClaudeActivityMonitor.shared.limited.contains(session.id)
            : CodexScreenActivity.shared.isUsageLimited(
                session.id, lifecycle: runtimeStore.runtime(for: session.id)?.lifecycle,
                isOpenCode: session.isOpenCodeSession,
            ) || Self.isLimitedGoal(currentGoalStatus(of: session))
    }

    /// A permission prompt, approval or choice the CLI shows; only the terminal can answer it.
    private func screenSelectionQuestion(_ session: WorkspaceSession, prompt: String) -> CockpitQuestion {
        var question = CockpitQuestion(
            sessionID: session.id, project: session.project,
            question: String(localized: "Wartet auf eine Auswahl im Terminal:", bundle: .main) + "\n\n" + prompt,
            route: .openOnly,
        )
        question.origin = prompt == TerminalChoicePage.hiddenListPrompt ? .hiddenList : .screenSelection
        return question
    }

    private func projectTitle(_ sessionID: SessionID) -> String {
        workspaceSessions.first { $0.id == sessionID }?.project
            ?? String(localized: "Unbekanntes Projekt", bundle: .main)
    }
}
