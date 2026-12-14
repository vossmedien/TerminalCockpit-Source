import Foundation

public extension OrchestrationState {
    /// The app-server reports a lifetime total for one thread, not the budget total.
    mutating func recordOrchestratorUsage(
        threadID: String,
        threadTokens: Int,
        previousThreadID: String?,
    ) {
        guard threadTokens >= 0 else { return }
        let observed = orchestratorThreadUsage[threadID]
            ?? (previousThreadID == threadID ? min(tokensUsed ?? 0, threadTokens) : 0)
        let increase = max(0, threadTokens - observed)
        let (sum, overflow) = (tokensUsed ?? 0).addingReportingOverflow(increase)
        tokensUsed = overflow ? Int.max : sum
        orchestratorThreadUsage[threadID] = max(observed, threadTokens)
    }

    /// Records one coordinator call from the thread's cumulative breakdown and returns its share.
    @discardableResult
    mutating func recordOrchestratorCall(
        threadID: String, cumulative: TokenUsage?, fallbackTokens: Int?, purpose: OrchestratorCallRecord.Purpose,
        model: String, escalated: Bool, date: Date = Date(),
    ) -> OrchestratorCallRecord {
        var breakdowns = orchestratorThreadBreakdown ?? [:]
        let usage: TokenUsage
        if let cumulative {
            usage = cumulative.since(breakdowns[threadID] ?? .zero)
            breakdowns[threadID] = cumulative
        } else {
            usage = TokenUsage(input: fallbackTokens ?? 0)
        }
        orchestratorThreadBreakdown = breakdowns
        let record = OrchestratorCallRecord(
            date: date,
            purpose: purpose,
            model: model,
            escalated: escalated,
            usage: usage,
        )
        calls = Array(((calls ?? []) + [record]).suffix(OrchestratorCallRecord.maximumStored))
        return record
    }

    /// All recorded coordinator calls added up.
    var orchestratorCallTotal: TokenUsage {
        (calls ?? []).reduce(.zero) { $0 + $1.usage }
    }
}
