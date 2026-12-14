import AccountRuntimeAdapter
import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    func writeRuntimeHandoffPackage(
        _ source: WorkspaceSession, transaction: RuntimeSwitchTransaction,
        goal: RuntimeHandoffGoal?,
    ) async throws -> RuntimeHandoffFile {
        let journal = try await captureRuntimeJournal(source)
        guard let segment = journal.segments.last,
              segment.threadID == source.threadID,
              journal.cursor(for: segment)?.complete == true else { throw RuntimeJournalError.unavailable }
        let worktree = await RuntimeHandoffWorktree.capture(URL(fileURLWithPath: source.path))
        let previous = journal.segments.last {
            $0.target.provider == transaction.intent.target.provider
                && $0.target.accountID == transaction.intent.target.accountID
                && $0.id != segment.id
        }
        let delta = previous.flatMap { prior in journal.records.last { $0.segment.id == prior.id }?.sequence } ?? 0
        let package = RuntimeHandoffPackage(
            requestID: transaction.intent.requestID, source: segment, target: transaction.intent.target,
            journalSequence: journal.sequence, deltaAfter: delta, goal: goal,
            work: .init(
                plan: WorkerChecklistText.openSteps(SessionChecklistMonitor.shared.lists[source.id]),
                pendingQuestions: handoffQuestions(for: source),
                changedFiles: worktree.files,
                diffStat: worktree.stat,
            ),
            acceptanceNonce: transaction.intent.acceptanceNonce,
        )
        guard workspaceSessions
            .contains(where: { RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(source) })
        else { throw RuntimeJournalError.bindingChanged }
        return try await RuntimeHandoffFileWriter.shared.write(package, journal: journal)
    }

    func runtimeHandoffGoal(_ source: WorkspaceSession) async throws -> RuntimeHandoffGoal? {
        guard let thread = source.threadID else { throw SessionCommandError.missingThreadID }
        if source.isClaudeSession {
            guard let conversation = UUID(uuidString: thread) else { throw RuntimeJournalError.bindingChanged }
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: source.accountID)
            let history = await Task.detached(priority: .utility) {
                ClaudeTranscript.read(
                    sessionID: conversation,
                    workingDirectory: URL(fileURLWithPath: source.path),
                    configurationDirectory: configuration,
                    tailBytes: Int.max,
                )
            }.value
            guard let history else { throw RuntimeJournalError.unavailable }
            if let achieved = history.achievedGoal {
                return .init(objective: achieved, state: "complete")
            }
            if let cleared = history.clearedGoal {
                return .init(objective: cleared, state: "cleared")
            }
            guard let objective = history.goalCondition else { return nil }
            // Refused credit stops the goal like a limit does: another account carries it on (2a9f6c31).
            let state = history.isUsageLimited || history.creditRefused ? "usageLimited"
                : history.isGoalPaused ? "paused"
                : history.hasActiveGoal ? "active" : "unknown"
            return .init(objective: objective, state: state)
        }
        if source.isOpenCodeSession {
            let home = OpenCodeSessionSupport.home(for: source.accountID)
            let goal = await Task.detached(priority: .utility) {
                OpenCodeSessionSupport.readGoal(home: home, sessionID: thread)
            }.value
            return goal.map { .init(objective: $0.objective, state: $0.status) }
        }
        if source.isAntigravitySession {
            return CockpitSessionAgentModes.shared.activeGoal(for: source.id).map {
                .init(objective: $0, state: "active")
            }
        }
        return try await codexHandoffGoal(source, threadID: thread)
    }

    private func codexHandoffGoal(_ source: WorkspaceSession, threadID: String) async throws -> RuntimeHandoffGoal? {
        guard let commands = sessionCommands else { throw SessionCommandError.accountUnavailable }
        let goal: CodexThreadGoalSnapshot?
        do {
            goal = try await commands.readThreadGoal(accountID: source.accountID, threadID: threadID)
        } catch where Self.isUnloadedThread(error) && isGoalFreeRole(source.id)
            && runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true {
            // A stopped lead keeps no goal to carry over, and only a goal read needs its thread loaded.
            return nil
        }
        return goal.map { .init(
            objective: $0.objective,
            state: $0.state.rawValue,
            nativeCreatedAt: $0.createdAt,
            tokenBudget: $0.tokenBudget,
        ) }
    }
}

extension CockpitRootView {
    /// Codex answers a goal read on a thread its app-server has not loaded so; its rollout is intact.
    /// After an app-server restart this is every stopped tile not touched since.
    nonisolated static func isUnloadedThread(_ error: Error) -> Bool {
        error.localizedDescription.localizedCaseInsensitiveContains("thread not loaded")
    }
}

enum RuntimeHandoffWorktree {
    static func capture(_ directory: URL) async -> (files: String, stat: String) {
        async let files = read(directory, arguments: ["-c", "core.fsmonitor=false", "status", "--porcelain=v1"])
        async let stat = read(directory, arguments: ["diff", "--no-ext-diff", "--no-color", "--stat", "HEAD"])
        return await (files, stat)
    }

    private static func read(_ directory: URL, arguments: [String]) async -> String {
        do {
            let result = try await GitProcessExecutor().execute(.init(directory: directory, arguments: arguments))
            guard result.status == 0 else { return "Nicht verfügbar; den aktuellen Repositoryzustand selbst prüfen." }
            guard let text = String(data: result.stdout, encoding: .utf8) else {
                return "Git-Ausgabe nicht als UTF-8 lesbar; Repositoryzustand selbst prüfen."
            }
            let suffix = result.stdoutTruncated ? "\nAusgabe gekürzt; Repositoryzustand vollständig prüfen." : ""
            return (text.isEmpty ? "Keine Änderungen beobachtet." : text) + suffix
        } catch { return "Nicht bestätigt; den aktuellen Repositoryzustand selbst prüfen." }
    }
}
