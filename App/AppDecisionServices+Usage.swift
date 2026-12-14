import CodexAPI
import CoreDomain
import Foundation
import JevDecisionAdapter
import UsageFeature

extension AppDecisionServices {
    static let usageSource = UsageSource(
        account: UsageAccount(
            id: AccountID(rawValue: UUID(uuid: (
                0xA6,
                0x53,
                0xDE,
                0x27,
                0x8C,
                0xDA,
                0x43,
                0xE5,
                0xBA,
                0xB8,
                0xBC,
                0xDA,
                0x1B,
                0xE6,
                0x06,
                0xAA,
            ))),
            alias: "Jev · OpenRouter",
        ),
        reader: OpenRouterUsageReader(),
    )
}

private struct OpenRouterUsageReader: CodexUsageReading {
    private let client = OpenRouterBalanceClient()

    /// Account credit changes slowly; five minutes matches the Claude quota freshness and keeps the
    /// monitor's one-minute wake-ups from sending a credential-bearing request every minute.
    func readUsage() async throws -> CodexUsageSnapshot {
        let balance = try await client.read()
        let now = Date()
        return CodexUsageSnapshot(
            limitName: "OpenRouter", plan: nil, primary: nil, secondary: nil,
            source: "OpenRouter · gemeinsames Kontoguthaben · /credits", fetchedAt: now,
            staleAt: now.addingTimeInterval(300), creditBalance: balance,
        )
    }

    func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }
}
