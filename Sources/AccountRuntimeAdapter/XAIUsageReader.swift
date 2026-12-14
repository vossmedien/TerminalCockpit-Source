import CodexAPI
import CoreDomain
import Foundation

public struct XAIUsageReader: CodexUsageReading {
    private let client: XAIBudgetClient?

    public init(
        teamID: String? = nil, credential: (@Sendable () async -> String?)? = nil,
        transport: XAIBudgetClient.Transport? = nil,
    ) {
        client = teamID.map { XAIBudgetClient(teamID: $0, credential: credential, transport: transport) }
    }

    public func readUsage() async throws -> CodexUsageSnapshot {
        guard let client else { return Self.snapshot(nil, now: Date()) }
        do {
            return try await Self.snapshot(client.read(), now: Date())
        } catch ProviderBudgetError.credential {
            throw CodexUsageReadError.authenticationRequired(
                message: "xAI-Guthaben benötigt einen separaten Management-Schlüssel und eine gültige Team-ID.",
            )
        }
    }

    static func snapshot(_ budget: XAIBudget?, now: Date) -> CodexUsageSnapshot {
        let source = budget == nil
            ? "xAI · Guthaben nicht abfragbar ohne Management-Schlüssel und Team-ID"
            : "xAI · gebuchter Prepaid-Ledgersaldo (USD) · Postpaid und noch ungebuchter Verbrauch nicht enthalten"
        let credit: AccountCreditBalance = budget.map {
            .init(
                isAvailable: $0.prepaidUSD > 0,
                amounts: [.init(currency: "USD", total: $0.prepaidUSD, granted: 0, toppedUp: 0)],
                hasFundingBreakdown: false,
            )
        } ?? .unqueryable
        return CodexUsageSnapshot(
            limitName: "xAI", plan: nil, primary: nil, secondary: nil, source: source,
            fetchedAt: now, staleAt: now.addingTimeInterval(budget == nil ? 86400 : 300), creditBalance: credit,
        )
    }

    public func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }
}
