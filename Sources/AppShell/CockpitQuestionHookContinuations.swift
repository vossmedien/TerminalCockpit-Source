import CoreDomain
import Foundation

/// A Claude turn that ended on "❓ Entscheidung:" while a goal runs is carried on by the goal's Stop hook
/// about 2 s later. No read saw the turn rest, so the question never reached the desk and could never
/// be owed, though the hook's feedback is no answer (#163, E2E 2012: Testkachel A, question O1). Each
/// such question is handed to the question center once, as its turn end would have been: the next read
/// no longer shows it, and it stays on the desk as owed (`ClosedQuestionTracker.isOwed`).
@MainActor
enum CockpitQuestionHookContinuations {
    /// Occurrences handed over already, by session; one per session is all a transcript can show.
    static var handed: [SessionID: String] = [:]
}

extension CockpitRootView {
    /// The hook-continued questions not handed over yet, like `claudeQuestion` builds a turn end. A session
    /// the coordinator supervises keeps its questions with the coordinator.
    func hookContinuedQuestions() -> [CockpitQuestion] {
        let coordinating = orchestration.map { $0.state.settings.enabled && !$0.isPaused } ?? false
        let supervised = coordinating
            ? Set(orchestration?.state.settings.selectedSessions.map(\.sessionID) ?? []) : []
        let tracked = questionCenter.trackedOccurrences
        var result: [CockpitQuestion] = []
        for session in workspaceSessions where session.isClaudeSession && !supervised.contains(session.id) {
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  let continued = ClaudeActivityMonitor.shared.attention[session.id]?.continuedQuestion,
                  CockpitQuestionHookContinuations.handed[session.id] != continued.occurrenceID
            else { continue }
            CockpitQuestionHookContinuations.handed[session.id] = continued.occurrenceID
            guard !tracked.contains(continued.occurrenceID) else { continue }
            let headline = String(localized: "Wartet auf deine Antwort.", bundle: .main)
            var question = CockpitQuestion(
                sessionID: session.id, project: session.project,
                question: headline + "\n\n" + Self.questionExcerpt(continued.text), route: .terminal,
            )
            question.fullText = continued.text
            question.askedAt = continued.date
            question.occurrenceID = continued.occurrenceID
            result.append(question)
            CockpitOrchestrationLog.logger.notice(
                "question of \(session.id.rawValue.uuidString, privacy: .public) carried on by its goal hook: owed",
            )
        }
        return result
    }
}
