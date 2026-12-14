import CodexAPI
import CodexRuntime
import CoreDomain
import Foundation
import ModelFeature

public extension LiveAccountRuntimeManager {
    func modelCatalog(accountID: AccountID, forceRefresh: Bool) async -> ModelCatalogState {
        if !forceRefresh, let cached = modelCatalogCache[accountID] {
            return .available(cached)
        }
        guard let source = sources[accountID] else {
            return .unavailable(String(localized: "Das Accountprofil ist nicht verfügbar.", bundle: .main))
        }
        do {
            let models: [CodexModelOption] = if profiles[accountID]?.usageProvider == .xai {
                try await xAIModels(profileID: accountID.rawValue)
            } else {
                try await source.readModels(includeHidden: true)
            }
            let snapshot = ModelCatalogSnapshot(accountID: accountID, models: models)
            modelCatalogCache[accountID] = snapshot
            return .available(snapshot)
        } catch {
            if let cached = modelCatalogCache[accountID] {
                return .available(cached)
            }
            return .unavailable(error.localizedDescription)
        }
    }
}

private extension LiveAccountRuntimeManager {
    func xAIModels(profileID: UUID) async throws -> [CodexModelOption] {
        let models = try await XAIModelsClient(credential: {
            guard let data = try? CodexProviderCredential.readXAI(profileID: profileID) else { return nil }
            return String(bytes: data, encoding: .utf8)
        }).read()
        return XAIModelCatalogBridge.options(models)
    }
}

/// App-server accounts (OpenAI and DeepSeek) read their catalog with `model/list`.
extension LiveAccountRuntimeManager: ModelCatalogSource {
    public func models(accountID: AccountID) async throws -> [CodexModelOption]? {
        guard sources[accountID] != nil else { return nil }
        switch await modelCatalog(accountID: accountID, forceRefresh: true) {
        case let .available(snapshot): return snapshot.models
        case let .unavailable(message): throw ModelCatalogReadError(message: message)
        }
    }
}

struct ModelCatalogReadError: LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}
