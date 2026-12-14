import CodexAPI
import CoreDomain
import Foundation

/// Every account's model catalog through one place: the first source that claims the account
/// supplies it. Local sources answer first and on every request. Any other catalog is kept for
/// `maxAge` in memory and in `store`, one fetch per account runs at a time, and a failed fetch is
/// not repeated before `retryAfter` unless forced.
public actor ModelCatalogRouter: ModelRuntimeManaging {
    private let sources: [any ModelCatalogSource]
    private let store: (any ModelCatalogPersisting)?
    private let maxAge: TimeInterval
    private let timeout: Duration
    private let retryAfter: TimeInterval
    private let now: @Sendable () -> Date
    private var cache: [AccountID: ModelCatalogSnapshot] = [:]
    private var storeLoad: Task<Void, Never>?
    private var flights: [AccountID: Task<ModelCatalogState, Never>] = [:]
    private var failures: [AccountID: (at: Date, message: String)] = [:]

    public init(
        sources: [any ModelCatalogSource], store: (any ModelCatalogPersisting)? = nil,
        maxAge: TimeInterval = 6 * 3600, timeout: Duration = .seconds(20), retryAfter: TimeInterval = 600,
        now: @escaping @Sendable () -> Date = { Date() },
    ) {
        self.sources = sources
        self.store = store
        self.maxAge = maxAge
        self.timeout = timeout
        self.retryAfter = retryAfter
        self.now = now
    }

    public func modelCatalog(accountID: AccountID, forceRefresh: Bool) async -> ModelCatalogState {
        await loadStore()
        if let local = await localCatalog(accountID) {
            return local
        }
        let cached = cache[accountID]
        if !forceRefresh, let cached, now().timeIntervalSince(cached.fetchedAt) < maxAge {
            return .available(cached)
        }
        if let flight = flights[accountID] {
            return await flight.value
        }
        if !forceRefresh, let failure = failures[accountID], now().timeIntervalSince(failure.at) < retryAfter {
            return cached.map(ModelCatalogState.available) ?? .unavailable(failure.message)
        }
        let flight = Task { await fetch(accountID) }
        flights[accountID] = flight
        return await flight.value
    }
}

private extension ModelCatalogRouter {
    func loadStore() async {
        if storeLoad == nil, let store {
            storeLoad = Task {
                let snapshots = await store.load()
                adopt(snapshots)
            }
        }
        await storeLoad?.value
    }

    func adopt(_ snapshots: [ModelCatalogSnapshot]) {
        for snapshot in snapshots where cache[snapshot.accountID] == nil {
            cache[snapshot.accountID] = snapshot
        }
    }

    /// A local source's answer, never cached: a catalog kept from before (or stored by an
    /// earlier version) is dropped. A local source that fails leaves the account to the others.
    func localCatalog(_ accountID: AccountID) async -> ModelCatalogState? {
        let local = sources.filter(\.isLocal)
        guard !local.isEmpty, let models = try? await claim(accountID, from: local) else { return nil }
        cache[accountID] = nil
        return .available(ModelCatalogSnapshot(accountID: accountID, models: models, fetchedAt: now()))
    }

    func fetch(_ accountID: AccountID) async -> ModelCatalogState {
        defer { flights[accountID] = nil }
        do {
            guard let models = try await claim(accountID, from: sources.filter { !$0.isLocal }) else {
                let message = String(localized: "Für diesen Account ist kein Modellkatalog verfügbar.", bundle: .main)
                return .unavailable(message)
            }
            let snapshot = ModelCatalogSnapshot(accountID: accountID, models: models, fetchedAt: now())
            cache[accountID] = snapshot
            failures[accountID] = nil
            let snapshots = cache.values.sorted { $0.accountID.rawValue.uuidString < $1.accountID.rawValue.uuidString }
            await store?.save(snapshots)
            return .available(snapshot)
        } catch {
            failures[accountID] = (now(), error.localizedDescription)
            return cache[accountID].map(ModelCatalogState.available) ?? .unavailable(error.localizedDescription)
        }
    }

    /// The first of `sources` that claims the account, within `timeout`. A source that ignores
    /// cancellation cannot hold the caller: the answer does not wait for it.
    func claim(_ accountID: AccountID, from sources: [any ModelCatalogSource]) async throws -> [CodexModelOption]? {
        let limit = timeout
        return try await withCheckedThrowingContinuation { continuation in
            let gate = ModelCatalogResumeGate(continuation)
            let work = Task {
                do {
                    var claimed: [CodexModelOption]?
                    for source in sources where claimed == nil {
                        claimed = try await source.models(accountID: accountID)
                    }
                    gate.resume(.success(claimed))
                } catch {
                    gate.resume(.failure(error))
                }
            }
            let timer = Task {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                work.cancel()
                gate.resume(.failure(ModelCatalogTimeout()))
            }
            Task {
                await work.value
                timer.cancel()
            }
        }
    }
}

struct ModelCatalogTimeout: LocalizedError {
    var errorDescription: String? {
        String(localized: "Der Modellkatalog ist nicht verfügbar.", bundle: .main)
    }
}

/// Resumes its continuation once: with the first result, the source's or the timeout's.
private final class ModelCatalogResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[CodexModelOption]?, Error>?

    init(_ continuation: CheckedContinuation<[CodexModelOption]?, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<[CodexModelOption]?, Error>) {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}
