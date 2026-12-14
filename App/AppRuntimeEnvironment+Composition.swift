import AccountRuntimeAdapter
import AppShell
import ModelFeature
import PersistenceAPI
import SQLitePersistenceAdapter

extension AppRuntimeEnvironment {
    /// A launch resumes nothing by itself until the user releases it (AC-S5).
    @MainActor
    static func makeLaunchGate(previousLaunchCrashed: Bool) -> CockpitRecoveryDecisionGate {
        CockpitRecoveryDecisionGate(previousLaunchCrashed: previousLaunchCrashed, holdsAtLaunch: true)
    }

    @MainActor
    static func makeAutomation(_ persistence: (any AppPersistence)?) -> CockpitAutomationCoordinator? {
        persistence.flatMap { $0 as? SQLiteAppPersistence }.map {
            CockpitAutomationCoordinator(persistence: $0)
        }
    }

    @MainActor
    static func makeModelCatalog(_ manager: LiveAccountRuntimeManager?) -> ModelCatalogRouter {
        var sources: [any ModelCatalogSource] = [
            ClaudeModelCatalogSource(), OpenCodeModelCatalogSource(), AntigravityModelCatalogSource(),
        ]
        if let manager {
            sources.append(manager)
        }
        return ModelCatalogRouter(
            sources: sources,
            store: ModelCatalogFileStore(fileURL: applicationSupportRoot().appending(path: "model-catalogs.json")),
        )
    }
}
