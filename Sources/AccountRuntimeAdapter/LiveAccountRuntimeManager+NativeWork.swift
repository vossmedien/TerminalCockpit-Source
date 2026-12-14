import CodexAppServerAdapter
import CoreDomain

public extension LiveAccountRuntimeManager {
    /// The existing source only decodes reads on the supplied original client; no helper is started.
    func existingNativeWorkSource(accountID: AccountID, historyAccountID: AccountID) async throws
        -> AppServerSessionSource? {
        let binding = try await orchestrationBinding(for: accountID, historyAccountID: historyAccountID)
        guard let principal = binding.providerAccountID, !principal.isEmpty else { return nil }
        if accountID == historyAccountID {
            return sources[accountID]
        }
        return historySources[.init(
            accountID: accountID, historyAccountID: historyAccountID, providerAccountID: principal,
        )]
    }
}
