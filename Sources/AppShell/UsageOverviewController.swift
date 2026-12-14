import CoreDomain
import Foundation
import Observation
import OrchestrationFeature
import ReleaseChannelFeature
import UsageFeature

struct UsageAccountRow: Identifiable, Equatable {
    let account: UsageAccount
    var state: AccountUsageState

    var id: AccountID {
        account.id
    }
}

@MainActor
@Observable
final class UsageOverviewController {
    private let manager: (any UsageRuntimeManaging)?
    /// Reuse the manager's native quota port; sidebar rows never authorize new work.
    var nativeQuotaReader: (any OrchestrationQuotaReading)? {
        manager as? any OrchestrationQuotaReading
    }

    private var additionalSources: [UsageSource]
    private let additionalEngine = UsageEngine()
    private var refreshRevisions: [AccountID: UInt64] = [:]
    private var didBootstrap = false
    private var isMonitoring = false
    private(set) var rows: [UsageAccountRow] = []
    private(set) var isRefreshing = false
    /// No provider holds a refresh longer: a read stuck behind a keychain dialog or a hanging
    /// request leaves its row as it was and the others update.
    var readDeadline: Duration = .seconds(20)
    /// The app runs this on the real clock; a test hands the bound over itself.
    var deadlineSleep: UsageDeadline.DurationSleeping = { try await Task.sleep(for: $0) }

    private let sourceProvider: (() -> [UsageSource])?

    init(
        manager: (any UsageRuntimeManaging)?, additionalSources: [UsageSource] = [],
        sourceProvider: (() -> [UsageSource])? = nil,
    ) {
        self.manager = manager
        self.additionalSources = additionalSources
        self.sourceProvider = sourceProvider
    }

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        await reloadAccounts()
        await refreshAll(policy: .ifStale)
    }

    func refresh() async {
        await reloadAccounts()
        await refreshAll(policy: .force)
    }

    /// A confirmed API budget changed. Reload its source and invalidate only that account,
    /// so a fresh cached balance or an old delayed read cannot hide the user's confirmation.
    func refreshAdditionalAccount(_ accountID: AccountID) async {
        refreshRevisions[accountID, default: 0] &+= 1
        await reloadAccounts()
        guard additionalSources.contains(where: { $0.account.id == accountID }) else { return }
        await additionalEngine.invalidate(accountID: accountID)
        let state = await readState(accountID, policy: .force)
        update(id: accountID, state: state)
    }

    /// "Status prüfen" for one account or API key: a forced read whatever the cache holds; `nil`
    /// when the account has no usage source.
    func refreshAccount(_ accountID: AccountID) async -> AccountUsageState? {
        refreshRevisions[accountID, default: 0] &+= 1
        await reloadAccounts()
        let additional = additionalSources.contains { $0.account.id == accountID }
        guard additional || rows.contains(where: { $0.id == accountID }) else { return nil }
        if additional {
            await additionalEngine.invalidate(accountID: accountID)
        }
        // At the deadline the check reports no answer instead of the row's older state.
        guard let state = await UsageDeadline.first(within: readDeadline, sleep: deadlineSleep, {
            await self.readStateNow(accountID, policy: .force)
        }) else { return .unavailable(message: String(localized: "keine Antwort des Anbieters", bundle: .main)) }
        update(id: accountID, state: state)
        return state
    }

    func monitor() async {
        guard !isMonitoring else { return }
        isMonitoring = true
        defer { isMonitoring = false }
        await reloadAccounts()
        await refreshAll(policy: .ifStale)
        // Abfrageschleife: Ereignis mit Rückfall; der Takt ist nur das Sicherheitsnetz, in Ruhe gering.
        while !Task.isCancelled {
            await reloadAccounts()
            let ids = rows.map(\.id)
            guard !ids.isEmpty else {
                try? await Task.sleep(for: .seconds(30))
                continue
            }
            await monitorOneCycle(ids: ids)
        }
    }

    func state(for accountID: AccountID) -> AccountUsageState? {
        rows.first(where: { $0.id == accountID })?.state
    }
}

extension UsageOverviewController {
    func reloadAccounts() async {
        // A key stored in the settings shows within a reload, without restarting the app.
        if let current = (sourceProvider ?? CockpitUsageSources.provider)?() {
            additionalSources = current
        }
        await additionalEngine.replaceSources(additionalSources)
        let managed = await manager?.usageAccounts() ?? []
        let additional = await additionalEngine.accounts()
        let accounts = managed + additional
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.state) })
        rows = accounts.map { UsageAccountRow(account: $0, state: previous[$0.id] ?? .loading) }
    }

    func refreshAll(policy: UsageRefreshPolicy) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let accounts = rows.map(\.account)
        await withTaskGroup(of: (AccountID, AccountUsageState).self) { group in
            for account in accounts {
                group.addTask {
                    await (account.id, self.readState(account.id, policy: policy))
                }
            }
            for await (id, state) in group {
                update(id: id, state: state)
            }
        }
    }

    func monitorOneCycle(ids: [AccountID]) async {
        await withTaskGroup(of: (AccountID, Bool).self) { group in
            for id in ids {
                group.addTask {
                    await (id, self.waitForEvent(id))
                }
            }
            for await (id, eventArrived) in group where !Task.isCancelled {
                let policy: UsageRefreshPolicy = eventArrived ? .force : .ifStale
                let state = await readState(id, policy: policy)
                update(id: id, state: state)
            }
        }
    }

    func update(id: AccountID, state: AccountUsageState) {
        guard let index = rows.firstIndex(where: { $0.id == id }),
              rows[index].state != state else { return }
        rows[index].state = state
    }

    private func readState(_ id: AccountID, policy: UsageRefreshPolicy) async -> AccountUsageState {
        let previous = state(for: id) ?? .loading
        let revision = refreshRevisions[id, default: 0]
        let read = await UsageDeadline.first(within: readDeadline, sleep: deadlineSleep) {
            await self.readStateNow(id, policy: policy)
        }
        guard refreshRevisions[id, default: 0] == revision else { return state(for: id) ?? .loading }
        return read ?? previous
    }

    private func readStateNow(_ id: AccountID, policy: UsageRefreshPolicy) async -> AccountUsageState {
        if additionalSources.contains(where: { $0.account.id == id }) {
            return await additionalEngine.state(for: id, policy: policy)
        }
        return await manager?.usageState(for: id, policy: policy) ?? .unavailable(message: "Anbieter nicht erreichbar.")
    }

    private func waitForEvent(_ id: AccountID) async -> Bool {
        if additionalSources.contains(where: { $0.account.id == id }) {
            return await additionalEngine.waitForEvent(for: id, timeout: .seconds(60))
        }
        return await manager?.waitForUsageEvent(for: id, timeout: .seconds(60)) ?? false
    }
}

/// The usage sources beside the accounts, as they stand now; set once by the app. Asked on every
/// accounts reload, so it only checks key presence and never reads a secret.
@MainActor
public enum CockpitUsageSources {
    public static var provider: (() -> [UsageSource])?
}

/// The operation's result, or `nil` at the deadline. Unstructured on purpose: a task group would
/// wait for a child that never returns.
enum UsageDeadline {
    /// A real sleep in the app; tests hand-drive it, so the bound is proven without measuring the
    /// host's wall clock.
    typealias DurationSleeping = @Sendable (Duration) async throws -> Void

    static func first<Value: Sendable>(
        within deadline: Duration,
        sleep: @escaping DurationSleeping = { try await Task.sleep(for: $0) },
        _ operation: @escaping @Sendable () async -> Value,
    ) async -> Value? {
        let once = Once<Value>()
        return await withCheckedContinuation { continuation in
            once.set(continuation)
            let work = Task {
                await once.resume(operation())
            }
            Task {
                try? await sleep(deadline)
                work.cancel()
                once.resume(nil)
            }
        }
    }

    private final class Once<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value?, Never>?

        func set(_ continuation: CheckedContinuation<Value?, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func resume(_ value: Value?) {
            let pending = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: value)
        }
    }
}
