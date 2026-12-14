import CoreDomain
import Foundation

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
