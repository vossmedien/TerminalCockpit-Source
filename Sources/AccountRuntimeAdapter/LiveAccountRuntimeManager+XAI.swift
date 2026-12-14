import AccountFeature
import CodexAPI
import CodexRuntime
import CoreDomain
import Foundation

public extension LiveAccountRuntimeManager {
    func xAIModels(apiKey: String) async throws -> [CodexModelOption] {
        let models = try await XAIModelsClient(credential: { apiKey }).read()
        return XAIModelCatalogBridge.options(models)
    }

    func addXAIAccount(
        alias: String, apiKey: String, selectedModel: String,
    ) async throws -> ManagedAccountProfile {
        guard let helper = Bundle.main.executableURL else { throw CodexProviderSetupError.helperUnavailable }
        let models = try await XAIModelsClient(credential: { apiKey }).read()
        guard XAIModelCatalogBridge.contains(selectedModel, in: models) else {
            throw CodexXAISetupError.modelUnavailable
        }
        let catalog = try XAIModelCatalogBridge.setupCatalog(models)
        let stored = try await registry.add(alias: alias, usageProvider: .xai)
        let location = await registry.location(for: stored)
        do {
            try CodexXAIProfileSetup.configure(
                runtimeProfile(for: location), profileID: stored.id.rawValue, credentialExecutable: helper,
                credentialArguments: ["--xai-credential", stored.id.rawValue.uuidString], selectedModel: selectedModel,
                languageModelsJSON: catalog,
            )
            try CodexProviderCredential.createXAI(apiKey, profileID: stored.id.rawValue)
        } catch {
            try await registry.remove(id: stored.id)
            throw error
        }
        await attach(stored)
        await publishRuntimes()
        guard let result = profiles[stored.id] else { throw LiveAccountRuntimeError.profileUnavailable }
        return result
    }
}
