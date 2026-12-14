import CoreDomain
import Foundation

/// The free OpenCode models a worker may get, refreshed from models.dev at app start and daily.
/// Like `ModelCatalogRouter`: kept for `maxAge` in memory and in `store`, one fetch at a time, a
/// failed fetch not repeated before `retryAfter` unless forced, the last good list kept on failure.
/// Every model ever seen stays in the store with its first and last sighting; only those of the
/// latest fetch are current. Policies come from the bundled table at each read, so a newer build's
/// table applies to stored models without a fetch.
public actor OpenCodeFreeModelCatalog {
    public typealias Fetch = @Sendable () async throws -> Data

    struct Stored: Codable, Equatable {
        var fetchedAt: Date
        var entries: [FreeModelCatalogEntry]
    }

    private let store: URL?
    private let policies: OpenCodeModelPolicies
    private let fetch: Fetch
    private let maxAge: TimeInterval
    private let retryAfter: TimeInterval
    private let now: @Sendable () -> Date
    private var stored: Stored?
    private var loaded = false
    private var flight: Task<Void, Never>?
    private var failedAt: Date?
    public private(set) var lastError: String?

    public init(
        store: URL?, policies: OpenCodeModelPolicies = .bundled, fetch: @escaping Fetch = OpenCodeFreeModelCatalog.live,
        maxAge: TimeInterval = 24 * 3600, retryAfter: TimeInterval = 600,
        now: @escaping @Sendable () -> Date = { Date() },
    ) {
        self.store = store
        self.policies = policies
        self.fetch = fetch
        self.maxAge = maxAge
        self.retryAfter = retryAfter
        self.now = now
    }

    /// The current free models with their recorded policy; unknown ones included, so the caller can
    /// tell the user which are held back (`FreeWorkerModelChoice.blocked`).
    public func models(forceRefresh: Bool = false) async -> [FreeModelCatalogEntry] {
        loadStore()
        let due = stored.map { now().timeIntervalSince($0.fetchedAt) >= maxAge } ?? true
        let backingOff = failedAt.map { now().timeIntervalSince($0) < retryAfter } ?? false
        if forceRefresh || (due && !backingOff) {
            if flight == nil {
                flight = Task { await refresh() }
            }
            await flight?.value
        }
        return current
    }

    public static let live: Fetch = {
        var request = URLRequest(url: ModelsDevCatalog.url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private var current: [FreeModelCatalogEntry] {
        guard let stored else { return [] }
        return stored.entries.filter { $0.lastSeen >= stored.fetchedAt }.map {
            var entry = $0
            entry.dataPolicy = policies.policy(for: entry.id)
            return entry
        }
    }

    private func refresh() async {
        defer { flight = nil }
        do {
            let models = try await ModelsDevCatalog.freeModels(in: fetch())
            let date = now()
            let entries = ModelsDevCatalog.merge(models, into: stored?.entries ?? [], policies: policies, now: date)
            stored = Stored(fetchedAt: date, entries: entries)
            failedAt = nil
            lastError = nil
            save()
        } catch {
            failedAt = now()
            lastError = error.localizedDescription
        }
    }

    private func loadStore() {
        guard !loaded else { return }
        loaded = true
        guard let store, let data = try? Data(contentsOf: store) else { return }
        stored = try? Self.decoder.decode(Stored.self, from: data)
    }

    private func save() {
        guard let store, let stored, let data = try? Self.encoder.encode(stored) else { return }
        try? FileManager.default.createDirectory(
            at: store.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try? data.write(to: store, options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
