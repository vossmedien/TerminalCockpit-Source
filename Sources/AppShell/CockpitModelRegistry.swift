import CoreDomain
import Foundation
import ModelFeature

/// The app's one dynamic model register (D1b): rebuilt from the providers' catalogs at start, every
/// `refreshInterval`, when accounts change and after a start failed on an unknown model. The file
/// is a cache only (registry and learned tier steps); the catalogs stay the source.
@MainActor
final class CockpitModelRegistry {
    static let shared = CockpitModelRegistry()
    static let refreshInterval: Duration = .seconds(1800)

    private(set) var registry = WorkerModelRegistry()
    private(set) var learning = ModelCapabilityLearning()
    /// The last selection's line, for diagnostics.
    private(set) var lastDecision: String?
    /// D5's acceptance per delegation; nil until D5 provides it, so tiers stay at their prior.
    var acceptanceFeed: (any DelegationAcceptanceFeed)? = CockpitDelegationAcceptanceFeed()
    private var loop: Task<Void, Never>?
    private var refresh: (@MainActor (Bool) async -> Void)?
    private let store: WorkerModelRegistryStore

    init(file: URL = OpenCodeSessionSupport.applicationSupport.appending(path: "WorkerModelRegistry.json")) {
        store = WorkerModelRegistryStore(file: file)
    }

    /// Starts the periodic refresh once per app run; the first window's root view supplies it. The
    /// cache is read off the main thread first. The periodic pass leaves the catalog router's cache
    /// age (6 h) to decide when a provider is asked again; usage windows are read live at every
    /// selection anyway.
    func start(refresh: @escaping @MainActor (Bool) async -> Void) {
        guard loop == nil else { return }
        self.refresh = refresh
        let store = store
        loop = Task { [weak self] in
            if let cache = await store.load(), let self, registry.models.isEmpty {
                registry = cache.registry
                learning = cache.learning
            }
            // Abfrageschleife: Anbieterkatalog (30-60 min), kein Push vom Anbieter; seltener Takt, keine Kosten in Ruhe.
            while !Task.isCancelled {
                await self?.refresh?(false)
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    /// Account changes and unknown models refresh at once, outside the periodic rhythm.
    func refreshNow(reason: String) {
        guard let refresh else { return }
        CockpitOrchestrationLog.logger.info("model registry refresh: \(reason, privacy: .public)")
        Task { await refresh(true) }
    }

    /// A start that failed because the provider no longer knows the model.
    func noteStartFailure(_ message: String) {
        let text = message.lowercased()
        let unknown = [
            "model_not_found", "unknown model", "invalid model", "does not exist", "not supported",
            "unbekanntes modell", "nicht im workerkatalog", "nicht bestätigt",
        ]
        guard unknown.contains(where: text.contains) else { return }
        refreshNow(reason: "start failed on a model")
    }

    func adopt(fresh: [RegistryModel], answered: Set<String>, now: Date = Date()) async {
        registry = registry.merged(fresh: fresh, answered: answered, now: now)
        if let feed = acceptanceFeed {
            let outcomes = await feed.outcomes()
            let moved = learning.apply(outcomes, models: registry.models, policy: Self.basePolicy)
            if !moved.isEmpty {
                CockpitOrchestrationLog.logger.notice(
                    "model registry tiers moved: \(moved.joined(separator: ", "), privacy: .public)",
                )
            }
        }
        save()
        let line = diagnosticsLine
        CockpitOrchestrationLog.logger.info("\(line, privacy: .public)")
    }

    func record(_ decision: WorkerModelDecision, delegation: String) {
        lastDecision = decision.log
        CockpitOrchestrationLog.logger.info(
            "model registry delegation \(delegation, privacy: .public): \(decision.log, privacy: .public)",
        )
    }

    /// Read-only state for diagnostics: size per provider, last refresh, last decision.
    var diagnosticsLine: String {
        let refreshed = registry.refreshedAt?.formatted(.iso8601) ?? "nie"
        return "Modellregister: \(registry.summary.isEmpty ? "leer" : registry.summary); Stand \(refreshed); "
            + "letzte Wahl: \(lastDecision ?? "-")"
    }

    /// The user's policy as data (updated 06.12.2026, TC#315): routine work uses the standard tier
    /// (Sonnet 5.5 / Antigravity medium) while demanding work keeps the strong tier (Opus 5.5 / high).
    static var basePolicy: WorkerModelPolicy {
        .init(
            cheaperBeyondMechanical: true, isCustomerProject: true,
            freeClasses: OpenCodeSessionSupport.workersEnabled ? FreeWorkerModelChoice.Enabled.current.classes : [],
        )
    }

    private func save() {
        let (store, cache) = (store, WorkerModelRegistryCache(registry: registry, learning: learning))
        Task { await store.save(cache) }
    }
}
