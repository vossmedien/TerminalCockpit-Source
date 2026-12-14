import CoreDomain
import Foundation
import OrchestrationFeature

/// Each summary owns its evaluator. Cancellation can never reach the coordinator or a source session.
public actor NativeSessionSummaryGenerator: SessionSummaryGenerating {
    private struct Evaluation {
        let codex: CodexOrchestrationRuntime
        let claude: ClaudeCoordinatorEvaluator
    }

    private let directory: URL
    private let profiles: @Sendable (AccountID) async throws -> CodexOrchestrationProfile
    private var evaluations: [UUID: Evaluation] = [:]

    public init(
        directory: URL,
        profiles: @escaping @Sendable (AccountID) async throws -> CodexOrchestrationProfile,
    ) {
        self.directory = directory
        self.profiles = profiles
    }

    public func generate(
        requestID: UUID, accountID: AccountID, prompt: String, model: OrchestrationModelSelection,
        claudeConfiguration: URL?, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        guard evaluations[requestID] == nil else { throw OrchestrationError.unavailable }
        let folder = directory.appending(path: requestID.uuidString)
        let evaluation = Evaluation(
            codex: CodexOrchestrationRuntime(
                neutralDirectory: folder, evaluationIsEphemeral: true, profileProvider: profiles,
            ),
            claude: ClaudeCoordinatorEvaluator(
                neutralDirectory: folder, configurationDirectory: claudeConfiguration, requiresSpawnAdmission: false,
            ),
        )
        evaluations[requestID] = evaluation
        do {
            let result = try await withTaskCancellationHandler {
                try await authorize()
                try Task.checkCancellation()
                if model.effectiveProvider == .claudeCode {
                    return try await evaluation.claude.evaluate(prompt: prompt, model: model, authorize: authorize)
                }
                return try await evaluation.codex.evaluate(
                    accountID: accountID, threadID: nil, prompt: prompt, model: model, authorize: authorize,
                )
            } onCancel: {
                Task { await self.cancel(requestID: requestID) }
            }
            try Task.checkCancellation()
            await finish(requestID, evaluation: evaluation, folder: folder)
            return result
        } catch {
            await finish(requestID, evaluation: evaluation, folder: folder)
            throw error
        }
    }

    public func cancel(requestID: UUID) async {
        guard let evaluation = evaluations[requestID] else { return }
        await evaluation.claude.cancel()
        await evaluation.codex.cancelEvaluation()
        await evaluation.codex.shutdown()
    }

    private func finish(_ id: UUID, evaluation: Evaluation, folder: URL) async {
        await evaluation.codex.shutdown()
        await evaluation.claude.cancel()
        evaluations[id] = nil
        try? FileManager.default.removeItem(at: folder)
    }
}
