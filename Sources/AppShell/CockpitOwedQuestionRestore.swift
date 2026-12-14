import AutomationDomain
import CoreDomain
import Foundation
import InboxFeature

/// Questions the user still owes an answer (`ClosedQuestionTracker.isOwed`) live in the question
/// center's memory, and no session shows them any more. Until 17.11.2026 a restart of the Cockpit lost
/// them and the Inbox marked them "Verfallen" on its first pass. The Inbox already keeps each one as a
/// waiting entry; after a restart the center takes them back from there, before that first pass, so they
/// stay on the desk and a late answer still reaches the session. Only an entry still waiting and not
/// ignored or archived by the user comes back: one answered, superseded or closed stays as it is.
@MainActor
enum CockpitOwedQuestionRestore {
    /// Rebuilds the owed turn-end questions of open Claude sessions from the Inbox entries. `eventID`
    /// gives the Inbox entry a question projects to; only a question that projects to exactly its own
    /// entry comes back, so provider, account, thread and occurrence all match.
    static func questions(
        from items: [InboxItem], sessions: [WorkspaceSession],
        stoppedProjects: Set<ProjectID> = [], stoppedSessions: Set<SessionID> = [], now: Date? = nil,
        eventID: (CockpitQuestion) -> String?,
    ) -> [CockpitQuestion] {
        let headline = String(localized: "Wartet auf deine Antwort.", bundle: .main) + "\n\n"
        var restored: [String: CockpitQuestion] = [:]
        for item in items where item.event.kind == .question && item.event.status == .waiting
            && item.disposition.visibility == .normal && item.event.body.hasPrefix(headline) {
            if let now, now.timeIntervalSince(item.event.createdAt) > ClosedQuestionTracker.owedMaxAge {
                continue
            }
            let source = item.event.source
            guard source.dialogKey == nil, let occurrence = source.questionID, !occurrence.isEmpty,
                  !occurrence.hasPrefix("codex-async-question|"),
                  let session = sessions.first(where: { $0.id == source.sessionID }), session.isClaudeSession,
                  !stoppedProjects.contains(session.projectID), !stoppedSessions.contains(session.id)
            else { continue }
            var question = CockpitQuestion(
                sessionID: session.id, project: session.project, question: item.event.body, route: .terminal,
            )
            question.askerLabel = source.label == session.project ? nil : source.label
            question.askedAt = item.event.createdAt
            question.occurrenceID = occurrence
            guard eventID(question) == item.id else { continue }
            restored[question.id] = restored[question.id] ?? question
        }
        return restored.values.sorted { $0.id < $1.id }
    }
}

extension CockpitQuestionCenter {
    /// Takes back the owed questions the Inbox kept over a restart (`CockpitOwedQuestionRestore`).
    func restoreOwed(_ questions: [CockpitQuestion], now: Date = Date()) {
        let held = Set(desk.map(\.id))
        closures.restore(questions.filter { !held.contains($0.id) }, now: now)
        if !owed.isEmpty {
            didChange()
        }
    }
}

extension CockpitRootView {
    /// Once per run, before the Inbox's first projection: the waiting questions and the snoozed ones, so
    /// a question the user put off for later comes back as well. One the session's history shows answered
    /// (just before the Cockpit quit, before the Inbox closed it) stays closed. Without that history or
    /// with a failed read it tries again on the next pass; until then nothing expires (`leavingDesk`).
    func restoreOwedQuestions(
        _ persistence: any InboxPersistence, history: [CockpitInboxQuestionResolution]?,
    ) async {
        guard !questionCenter.closures.didRestore, let history else { return }
        let answered = Set(history.filter(\.isAnswered).map(\.occurrenceID))
        var items: [InboxItem] = []
        for filter in [InboxQuery.Filter.decisions, .snoozed] {
            guard let page = try? await persistence.inboxPage(.init(filter: filter, kind: .question, limit: 200))
            else { return }
            items += page.items
        }
        guard !questionCenter.closures.didRestore else { return }
        let latch = CockpitScopeStopLatch.shared
        let stoppedProjects: Set<ProjectID> = latch.loadFailed ? [] : latch.state.projects
        let stoppedSessions: Set<SessionID> = latch.loadFailed ? [] : latch.state.sessions
        let questions = CockpitOwedQuestionRestore.questions(
            from: items, sessions: workspaceSessions,
            stoppedProjects: stoppedProjects, stoppedSessions: stoppedSessions, now: Date(),
        ) {
            inboxQuestionOccurrence($0).map(CockpitInboxProjection.questionEventID)
        }.filter { !answered.contains($0.occurrenceID ?? "") }
        questionCenter.restoreOwed(questions)
        if !questions.isEmpty {
            CockpitOrchestrationLog.logger.notice("questions: \(questions.count) owed taken back from the Inbox")
        }
    }
}
