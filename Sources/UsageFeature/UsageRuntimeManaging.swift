import CoreDomain
import Foundation

public protocol UsageRuntimeManaging: Sendable {
    func usageAccounts() async -> [UsageAccount]
    func usageState(for accountID: AccountID, policy: UsageRefreshPolicy) async -> AccountUsageState
    func waitForUsageEvent(for accountID: AccountID, timeout: Duration) async -> Bool
}
