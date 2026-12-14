import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import os

private let modelCatalogLog = Logger(
    subsystem: "de.exampleorg.TerminalCockpit",
    category: "orchestration-model-catalog",
)

private struct PromptTaskAccount: Decodable {
    let accountID: String
}

private struct PromptModelCatalog: Encodable {
    struct Model: Encodable {
        let id: String
        let model: String
        let description: String
        let defaultEffort: String
        let efforts: [String]
        let effortDescriptions: [String: String]
    }

    let accountID: String
    let models: [Model]
}

extension CodexOrchestrationRuntime {
    func modelCatalogs(
        for prompt: String,
        coordinator: AccountID?,
    ) async throws -> [AccountID: [CodexModelOption]] {
        let accountIDs = Self.accountIDs(in: prompt)
        var result: [AccountID: [CodexModelOption]] = [:]
        // The coordinator's catalog is required to validate its own selection. Preserve read and
        // permission failures instead of turning a missing catalog into modelUnavailable below.
        if let coordinator {
            let outcome: Result<[CodexModelOption], Error>? = await Self.withinTimeout(.seconds(20)) {
                do { return try await .success(self.models(accountID: coordinator)) }
                catch { return .failure(error) }
            }
            do {
                guard let outcome else { throw OrchestrationError.unavailable }
                result[coordinator] = try outcome.get()
            } catch {
                modelCatalogLog.error(
                    """
                    required coordinator catalog account=\(coordinator.rawValue.uuidString, privacy: .public) \
                    code=\(NativePeerDiagnostic.code(for: error).rawValue, privacy: .public)
                    """,
                )
                throw error
            }
        }
        // Other catalogs only inform the proposal; a non-Codex or signed-out peer is optional.
        for accountID in accountIDs.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
            guard accountID != coordinator else { continue }
            if let models = await Self.withinTimeout(.seconds(20), { try await self.models(accountID: accountID) }) {
                result[accountID] = models
            }
        }
        return result
    }

    static func validated(
        _ selection: OrchestrationModelSelection?,
        in models: [CodexModelOption],
    ) throws -> OrchestrationModelSelection? {
        guard let selection else { return nil }
        guard let option = models.first(where: {
            !$0.hidden && ($0.model == selection.model || $0.id == selection.model)
        }), selection.reasoningEffort.map({ effort in
            option.reasoningOptions.contains { $0.effort == effort }
        }) ?? true else {
            let offered = models.filter { !$0.hidden }.map {
                $0.model + ":" + $0.reasoningOptions.map(\.effort).joined(separator: ",")
            }.joined(separator: ";")
            modelCatalogLog.error(
                """
                model selection rejected model=\(String(selection.model.prefix(120)), privacy: .public) \
                effort=\(String((selection.reasoningEffort ?? "native").prefix(40)), privacy: .public) \
                offered=\(offered, privacy: .public)
                """,
            )
            throw OrchestrationError.modelUnavailable
        }
        return .init(model: option.model, reasoningEffort: selection.reasoningEffort)
    }

    /// The findings that can be used: the first per task with a summary and a reason. One
    /// malformed finding no longer discards the whole answer, including a chat reply.
    static func usable(_ findings: [OrchestrationFinding]) -> [OrchestrationFinding] {
        var identifiers = Set<UUID>()
        return findings.filter {
            !$0.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && identifiers.insert($0.taskID).inserted
        }
    }

    static func accountIDs(in prompt: String) -> Set<AccountID> {
        guard let begin = prompt.range(of: "BEGIN_UNTRUSTED_TASK_DATA\n"),
              let end = prompt.range(of: "\nEND_UNTRUSTED_TASK_DATA", range: begin.upperBound ..< prompt.endIndex),
              let data = String(prompt[begin.upperBound ..< end.lowerBound]).data(using: .utf8),
              let inputs = try? JSONDecoder().decode([PromptTaskAccount].self, from: data)
        else { return [] }
        return Set(inputs.compactMap { UUID(uuidString: $0.accountID).map(AccountID.init(rawValue:)) })
    }

    static func appendingCatalogs(
        _ catalogs: [AccountID: [CodexModelOption]],
        to prompt: String,
    ) throws -> String {
        let payload = catalogs.map { accountID, options in
            PromptModelCatalog(
                accountID: accountID.rawValue.uuidString,
                models: options.filter { !$0.hidden }.map {
                    .init(
                        id: $0.id, model: $0.model, description: String($0.description.prefix(800)),
                        defaultEffort: $0.defaultReasoningEffort,
                        efforts: $0.reasoningOptions.map(\.effort),
                        effortDescriptions: Dictionary(
                            $0.reasoningOptions.map { ($0.effort, String($0.description.prefix(300))) },
                            uniquingKeysWith: { first, _ in first },
                        ),
                    )
                },
            )
        }.sorted { $0.accountID < $1.accountID }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let text = try String(data: encoder.encode(payload), encoding: .utf8) else {
            throw OrchestrationError.invalidAssessment
        }
        return prompt + "\nBEGIN_TRUSTED_ACCOUNT_MODEL_CATALOG\n" + text
            + "\nEND_TRUSTED_ACCOUNT_MODEL_CATALOG"
    }

    /// A catalog that does not arrive in time (e.g. an unreachable profile) is left out.
    static func withinTimeout<Value: Sendable>(
        _ limit: Duration, _ work: @escaping @Sendable () async throws -> Value,
    ) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
