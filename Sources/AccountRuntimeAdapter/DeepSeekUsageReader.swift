import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation

struct DeepSeekUsageReader: CodexUsageReading {
    let profileID: UUID
    let client = CodexDeepSeekBalanceClient()

    func readUsage() async throws -> CodexUsageSnapshot {
        let value: CodexDeepSeekBalance
        do {
            value = try await client.read(profileID: profileID)
        } catch CodexDeepSeekBalanceError.authenticationRequired {
            throw CodexUsageReadError.authenticationRequired(message: String(
                localized: "DeepSeek hat den API-Schlüssel abgelehnt. Bitte den Anbieterzugang prüfen.", bundle: .main,
            ))
        }
        let fetchedAt = Date()
        return CodexUsageSnapshot(
            limitName: "DeepSeek", plan: nil, primary: nil, secondary: nil,
            source: "DeepSeek · /user/balance", fetchedAt: fetchedAt,
            staleAt: fetchedAt.addingTimeInterval(60),
            creditBalance: .init(isAvailable: value.isAvailable, amounts: value.entries.map {
                .init(currency: $0.currency, total: $0.total, granted: $0.granted, toppedUp: $0.toppedUp)
            }),
        )
    }

    func waitForUsageUpdate(timeout: Duration) async -> Bool {
        // This provider has no native usage event stream. Refresh through the existing freshness policy.
        try? await Task.sleep(for: timeout)
        return false
    }
}

extension LiveAccountRuntimeManager {
    func usageReader(for source: AppServerSessionSource) -> any CodexUsageReading {
        if profiles[source.account.id]?.usageProvider == .deepseek {
            return DeepSeekUsageReader(profileID: source.account.id.rawValue)
        }
        if profiles[source.account.id]?.usageProvider == .xai {
            // Billing needs an independent management credential and team ID. Never reuse inference access.
            return XAIUsageReader()
        }
        return source
    }
}
