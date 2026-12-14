import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI
import UserNotifications

/// The free OpenCode models, refreshed at app start and then daily off the main thread
/// (`OpenCodeFreeModelCatalog` decides when a fetch is due). A new free model becomes selectable as
/// soon as the bundled policy table records its data policy; one without stays blocked and the user
/// gets one info note per newly blocked model (user decision 17.10.2026).
@MainActor
final class OpenCodeFreeModels {
    static let shared = OpenCodeFreeModels()
    static let notifiedKey = "cockpit.opencode.blocked-models-notified"
    /// How often the loop asks the catalog; the catalog itself fetches at most daily.
    static let checkInterval: Duration = .seconds(3600)

    private let catalog = OpenCodeFreeModelCatalog(
        store: OpenCodeSessionSupport.applicationSupport.appending(path: "OpenCodeFreeModels.json"),
    )
    private(set) var models: [FreeModelCatalogEntry] = []
    private var loop: Task<Void, Never>?

    /// Starts the refresh once per app run; further windows join it.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            // Abfrageschleife: Katalog der freien Modelle (30-60 min), kein Push; seltener Takt, keine Kosten in Ruhe.
            while !Task.isCancelled {
                guard let catalog = self?.catalog else { return }
                let models = await catalog.models()
                self?.adopt(models)
                try? await Task.sleep(for: Self.checkInterval)
            }
        }
    }

    /// The free model a worker of `taskClass` in `project` may run, or nil: customer projects, other
    /// classes, unknown policies and a missing `opencode` executable never get one. Delegation routing
    /// (D1) calls this for its free choice; leads and the coordinator never do.
    func freeWorkerModel(for project: PersistedProject, taskClass: DelegationTaskClass) -> FreeModelCatalogEntry? {
        guard OpenCodeSessionSupport.workersEnabled, OpenCodeSessionSupport.isInstalled else { return nil }
        return FreeWorkerModelChoice.preferred(
            models, taskClass: taskClass.rawValue, isCustomerProject: CockpitCustomerProjects.isCustomer(project),
        )
    }

    private func adopt(_ models: [FreeModelCatalogEntry]) {
        self.models = models
        noteBlocked(FreeWorkerModelChoice.blocked(models).map(\.id))
    }

    private func noteBlocked(_ ids: [String], defaults: UserDefaults = .cockpit) {
        let notified = Set(defaults.stringArray(forKey: Self.notifiedKey) ?? [])
        let new = ids.filter { !notified.contains($0) }
        guard !new.isEmpty else { return }
        defaults.set((notified.union(new)).sorted(), forKey: Self.notifiedKey)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Kostenlose OpenCode-Modelle gesperrt", bundle: .main)
        content.body = String(
            localized: "Datenschutz-Policy nicht erfasst, daher nicht wählbar: \(new.joined(separator: ", "))",
            bundle: .main,
        )
        let request = UNNotificationRequest(identifier: "opencode-blocked-models", content: content, trigger: nil)
        CockpitNotificationTargets.add(request) { error in
            CockpitOrchestrationLog.logger.notice(
                "opencode blocked models notice \(error == nil ? "posted" : "failed", privacy: .public)",
            )
        }
    }
}
