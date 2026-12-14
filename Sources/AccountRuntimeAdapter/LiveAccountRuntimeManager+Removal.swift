import CodexRuntime
import CoreDomain

public extension LiveAccountRuntimeManager {
    func removeAccount(id: AccountID) async throws {
        systemCheckBlockedAccountIDs.insert(id)
        defer { systemCheckBlockedAccountIDs.remove(id) }
        await cancelAndAwaitSystemCheck(for: id)
        if profiles[id]?.usageProvider == .xai {
            try CodexProviderCredential.removeXAI(profileID: id.rawValue)
        } else {
            try CodexProviderCredential.remove(profileID: id.rawValue)
        }
        await stopHistorySources(involving: id)
        await sources[id]?.stop()
        sources[id] = nil
        modelCatalogCache[id] = nil
        accountClients[id] = nil
        profiles[id] = nil
        try await registry.remove(id: id)
        await publishRuntimes()
    }
}
