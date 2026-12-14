import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation

struct NativeHistorySourceKey: Hashable {
    let accountID: AccountID
    let historyAccountID: AccountID
    let providerAccountID: String
}

public extension LiveAccountRuntimeManager {
    /// Reuses registered storage without copying authentication, rollouts or native goals.
    func orchestrationBinding(for id: AccountID, historyAccountID: AccountID) async throws
        -> (profile: CodexRuntimeProfile, providerAccountID: String?) {
        let authentication = try await orchestrationBinding(for: id)
        guard historyAccountID != id else { return authentication }
        guard let history = profiles[historyAccountID],
              (profiles[id]?.usageProvider ?? .codex) == .codex,
              (history.usageProvider ?? .codex) == .codex,
              authentication.providerAccountID != nil
        else { throw LiveAccountRuntimeError.profileUnavailable }
        let storage = runtimeProfile(for: history.location)
        let auth = authentication.profile
        var combined = CodexRuntimeProfile(
            homeDirectory: auth.homeDirectory, sqliteDirectory: storage.sqliteDirectory,
            logDirectory: auth.logDirectory, homeOwnership: auth.homeOwnership,
            historyDirectory: storage.historyDirectory,
        )
        combined.extraArguments = auth.extraArguments
        return (combined, authentication.providerAccountID)
    }
}

extension LiveAccountRuntimeManager {
    func bindHistoryCommanders() async {
        await commands.setHistoryCommanderProvider { [weak self] accountID, historyID in
            guard let self else { throw LiveAccountRuntimeError.profileUnavailable }
            return try await historySource(accountID: accountID, historyAccountID: historyID)
        }
    }

    func historySource(accountID: AccountID, historyAccountID: AccountID) async throws -> AppServerSessionSource {
        let binding = try await orchestrationBinding(for: accountID, historyAccountID: historyAccountID)
        guard let principal = binding.providerAccountID, let account = profiles[accountID] else {
            throw LiveAccountRuntimeError.profileUnavailable
        }
        let key = NativeHistorySourceKey(
            accountID: accountID, historyAccountID: historyAccountID, providerAccountID: principal,
        )
        if let source = historySources[key] {
            return source
        }
        let source = AppServerSessionSource(
            account: .init(id: accountID, name: account.alias), executableURL: executableURL,
            profile: binding.profile, expectedProviderAccountID: principal,
        )
        historySources[key] = source
        return source
    }

    func stopHistorySources(involving id: AccountID) async {
        let keys = historySources.keys.filter { $0.accountID == id || $0.historyAccountID == id }
        for key in keys {
            let source = historySources.removeValue(forKey: key)
            await source?.stop()
        }
    }
}
