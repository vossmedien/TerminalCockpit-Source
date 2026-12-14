import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature
import SessionInsightFeature

extension CockpitRootView {
    func independentHandoffContext(
        from source: WorkspaceSession, reference: ProjectSessionReference?,
    ) async throws -> (context: CodexHandoffContext, archivePath: String) {
        if source.isClaudeSession {
            return try await independentClaudeContext(from: source)
        }
        guard let sessionCommands, let reference else { throw SessionCommandError.missingThreadID }
        let snapshot = try await sessionCommands.readIndependentHandoffSnapshot(reference)
        let questions = handoffQuestions(for: source)
        let state = (snapshot.goalState?.rawValue ?? "kein bestätigtes natives Goal")
            + (snapshot.tokenBudget.map { "; Tokenbudget: \($0)" } ?? "")
        return (IndependentHandoffContext.make(
            context: snapshot.context, sourceTitle: "\(source.project) · \(source.session)",
            sourceThreadID: reference.threadID, sourcePath: source.path,
            goalState: state,
            pendingQuestion: questions,
        ), "")
    }

    func independentClaudeContext(
        from source: WorkspaceSession,
    ) async throws -> (context: CodexHandoffContext, archivePath: String) {
        try await waitForClaudeHandoffSnapshot(source)
        let archive = try await archiveClaudeContext(source)
        return independentClaudeContext(from: source, archive: archive)
    }

    func independentClaudeContext(
        from source: WorkspaceSession, archive: ClaudeHandoffArchive.Result,
    ) -> (context: CodexHandoffContext, archivePath: String) {
        let limited = archive.isUsageLimited || sourceHasLimitScreen(source)
        let wait = CockpitClaudeGoalWaits.wait(for: source.id)
        let goal = archive.achievedGoal == nil
            ? archive.goalCondition ?? CockpitClaudeGoals.goal(for: source.id) ?? wait?.goal : nil
        let history = archive.recentMessages.suffix(16).map {
            CodexVisibleMessage(role: $0.role == .user ? .user : .assistant, text: String($0.text.prefix(1250)))
        }
        let state = "aktiv: \(archive.hasActiveGoal); pausiert: \(archive.isGoalPaused || wait != nil); "
            + "CLI-Limit: \(limited); erreicht: \(archive.achievedGoal ?? "nicht belegt")"
        let references = """
        Lies die private Übergabeanleitung: \(archive.instructionsURL.path)
        Vollständiger lesbarer Verlauf: \(archive.conversationURL.path)
        Manifest und Vollarchiv: \(archive.manifestURL.path)
        Das Archiv enthält \(archive.messageCount) sichtbare Nachrichten sowie Werkzeugbelege und Helfer.
        Lies benötigte ältere Passagen; der Ausschnitt allein ist kein vollständiger Arbeitsstand.
        """
        let context = IndependentHandoffContext.make(
            context: .init(
                visibleHistory: Array(history), goal: goal,
                lastPlan: WorkerChecklistText.openSteps(SessionChecklistMonitor.shared.lists[source.id]),
                omittedMessageCount: max(0, archive.messageCount - history.count),
                coverage: .init(truncatedMessageCount: archive.recentMessages.suffix(16).filter { $0.text.count > 1250 }
                    .count),
            ), sourceTitle: "\(source.project) · \(source.session)", sourceThreadID: source.threadID ?? "",
            sourcePath: source.path, goalState: state,
            pendingQuestion: handoffQuestions(for: source)
                ?? archive.pendingQuestion.flatMap { IndependentHandoffContext.isQuotaChoice($0) ? nil : $0 }
                ?? wait?.waitingFor,
            archiveReferences: references,
        )
        return (context, archive.archiveDirectory.path)
    }

    /// Limits and dialogs are waiting states, even if the transcript still has an unfinished tool call.
    /// The wait is bounded, logs its facts and reports the step so the sheet can show what it waits for.
    func waitForClaudeHandoffSnapshot(_ source: WorkspaceSession) async throws {
        guard let conversation = source.threadID.flatMap(UUID.init(uuidString:)) else {
            throw SessionCommandError.missingThreadID
        }
        let directory = URL(fileURLWithPath: source.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: source.accountID)
        let logged = ClaudeHandoffWaitLog()
        try await ClaudeHandoffWait.wait(
            deadline: ContinuousClock.now.advanced(by: .seconds(300)),
            onProbe: { probe in logged.note(probe) },
            probe: {
                let read = await Task.detached(priority: .utility) {
                    ClaudeTranscript.read(
                        sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                        tailBytes: 300_000,
                    )
                }.value
                guard let transcript = read else { throw ClaudeHandoffArchive.Error.missingTranscript }
                let lastWrite = [transcript.lastActivity, transcript.pendingToolUseAt].compactMap(\.self).max()
                return ClaudeHandoffWait.Probe(
                    isActive: transcript.isActive(),
                    lastWriteAge: lastWrite.map { Date().timeIntervalSince($0) },
                    pendingToolUse: transcript.pendingToolUseAt != nil,
                    usageLimited: transcript.isUsageLimited,
                    hasQuestion: handoffQuestions(for: source) != nil,
                    limitScreen: sourceHasLimitScreen(source),
                )
            },
        )
    }

    /// Writes the wait facts at most every ten seconds and only when they changed: a five minute wait must
    /// not flood the log, but the next block has to be readable.
    private final class ClaudeHandoffWaitLog: @unchecked Sendable {
        private var lastLine = ""
        private var lastWritten: ContinuousClock.Instant?

        func note(_ probe: ClaudeHandoffWait.Probe) {
            let line = ClaudeHandoffWait.describe(probe)
            let now = ContinuousClock.now
            if line == lastLine, let lastWritten, now - lastWritten < .seconds(10) {
                return
            }
            lastLine = line
            lastWritten = now
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
    }

    func handoffQuestions(for source: WorkspaceSession) -> String? {
        let questions = questionCenter.all.filter { $0.sessionID == source.id && !questionCenter.wasAnswered($0) }
            .filter {
                !IndependentHandoffContext.isQuotaChoice(
                    $0.question + "\n" + $0.choices.map(\.label).joined(separator: "\n"),
                )
            }
            .map { String($0.question.prefix(2000)) }
        return questions.isEmpty ? nil : String(questions.joined(separator: "\n\n").prefix(6000))
    }

    private func sourceHasLimitScreen(_ source: WorkspaceSession) -> Bool {
        let screen = runtimeStore.runtime(for: source.id)?.lifecycle.liveScreenText ?? ""
        return CockpitJevTriage.isLimitScreen(screen) || IndependentHandoffContext.isQuotaChoice(screen)
            || ClaudeUsageLimitMenu.isShown(on: screen)
    }
}
