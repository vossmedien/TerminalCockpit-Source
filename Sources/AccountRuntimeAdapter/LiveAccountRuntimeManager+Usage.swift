import AccountFeature
import CodexAPI
import CoreDomain
import Foundation
import UsageFeature

public extension LiveAccountRuntimeManager {
    func usageAccounts() async -> [UsageAccount] {
        await usageEngine.accounts()
    }

    func usageState(
        for accountID: AccountID,
        policy: UsageRefreshPolicy,
    ) async -> AccountUsageState {
        guard let profile = profiles[accountID] else {
            return .unavailable(message: String(localized: "Das Accountprofil ist nicht verfügbar.", bundle: .main))
        }
        if case let .reauthenticationRequired(message) = profile.status {
            return .authRequired(message: message)
        }
        let state = await usageEngine.state(for: accountID, policy: policy)
        guard case .unavailable = state else { return state }

        let status = await refreshStatusWithoutTokenRefresh(accountID)
        if case let .reauthenticationRequired(message) = status {
            return .authRequired(message: message)
        }
        return state
    }

    func waitForUsageEvent(for accountID: AccountID, timeout: Duration) async -> Bool {
        await usageEngine.waitForEvent(for: accountID, timeout: timeout)
    }
}

private extension LiveAccountRuntimeManager {
    func refreshStatusWithoutTokenRefresh(_ id: AccountID) async -> CodexAccountStatus {
        guard let source = sources[id] else {
            return .unavailable(message: String(
                localized: "Der Codex-Accountstatus ist momentan nicht erreichbar.",
                bundle: .main,
            ))
        }
        let status = await source.status(refreshToken: false)
        // A transient usage failure must not replace the principal verified during bootstrap.
        if case .unavailable = status {
            return status
        }
        updateStatus(status, for: id)
        return status
    }
}
