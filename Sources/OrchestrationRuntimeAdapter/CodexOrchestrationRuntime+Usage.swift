import CodexAppServerProtocol
import CoreDomain
import Foundation

extension CodexOrchestrationRuntime {
    /// Token totals and model reroutes of the coordinator thread; true when the event was one.
    func recordEvaluationUsage(method: String, fields: [String: JSONValue], threadID: String) -> Bool {
        if method == "thread/tokenUsage/updated",
           let totals = fields["tokenUsage"]?.objectValue?["total"]?.objectValue,
           let total = totals["totalTokens"]?.integerValue {
            tokenTotals[threadID] = total
            tokenBreakdowns[threadID] = Self.breakdown(totals)
            return true
        }
        if method == "model/rerouted", let model = fields["toModel"]?.stringValue {
            evaluationModels[threadID] = model
            return true
        }
        return false
    }

    /// Codex counts cached input inside `inputTokens`; the breakdown keeps the two apart.
    static func breakdown(_ totals: [String: JSONValue]) -> TokenUsage {
        let input = totals["inputTokens"]?.integerValue ?? 0
        let cached = totals["cachedInputTokens"]?.integerValue ?? 0
        return TokenUsage(
            input: input - cached, cachedInput: cached, cacheWrite: totals["cacheWriteInputTokens"]?.integerValue ?? 0,
            output: totals["outputTokens"]?.integerValue ?? 0,
        )
    }
}
