import CodexAPI
import CoreDomain
import Foundation

public actor SessionCatalog {
    public struct AccountRefreshResult: Equatable, Sendable {
        public let account: CodexAccountDescriptor
        public let generation: UInt64
        public let failures: [SessionCatalogFailure]
        public let wasApplied: Bool

        public var isFreshSuccess: Bool {
            wasApplied && failures.isEmpty
        }
    }

    struct AccountCache: Sendable {
        let account: CodexAccountDescriptor
        let records: [CodexSessionRecord]
        let loadedAt: Date
        let sourceAvailable: Bool
    }

    private struct LoadResult: Sendable {
        let account: CodexAccountDescriptor
        let records: [CodexSessionRecord]?
        let error: String?
    }

    private struct RefreshOutcome: Sendable {
        let generations: [AccountID: UInt64]
        let appliedAccountIDs: Set<AccountID>
        let failures: [SessionCatalogFailure]
    }

    private var sources: [any CodexSessionSource]
    private let cacheLifetime: TimeInterval
    private let maximumReferencesPerAccount: Int
    private var cache: [CodexAccountDescriptor: AccountCache] = [:]
    private var refreshGenerations: [AccountID: UInt64] = [:]

    public init(
        sources: [any CodexSessionSource],
        cacheLifetime: TimeInterval = 30,
        maximumReferencesPerAccount: Int = 2000,
    ) {
        self.sources = sources
        self.cacheLifetime = cacheLifetime
        self.maximumReferencesPerAccount = maximumReferencesPerAccount
    }

    public var hasSources: Bool {
        !sources.isEmpty
    }

    public func replaceSources(_ sources: [any CodexSessionSource]) {
        let affectedAccountIDs = Set(self.sources.map(\.account.id) + sources.map(\.account.id))
        for accountID in affectedAccountIDs {
            refreshGenerations[accountID] = (refreshGenerations[accountID] ?? 0) &+ 1
        }
        let accounts = Set(sources.map(\.account))
        self.sources = sources
        cache = cache.filter { accounts.contains($0.key) }
    }

    public func sessions(
        forProjectAt projectURL: URL,
        metadata: [CodexThreadKey: SessionPresentationMetadata] = [:],
        forceRefresh: Bool = false,
        now: Date = Date(),
    ) async -> ProjectSessionCatalogSnapshot {
        let usedCachedData = !forceRefresh && hasFreshCache(at: now)
        var failures: [SessionCatalogFailure] = []
        if !usedCachedData {
            failures = await refresh(now: now, sources: sources).failures
        }
        return snapshot(
            forProjectAt: projectURL,
            metadata: metadata,
            failures: failures,
            usedCachedData: usedCachedData,
            now: now,
        )
    }

    public func refresh(
        account: CodexAccountDescriptor,
        now: Date = Date(),
    ) async -> AccountRefreshResult {
        let matchingSources = sources.filter { $0.account.id == account.id }
        guard !matchingSources.isEmpty else {
            return AccountRefreshResult(
                account: account,
                generation: refreshGenerations[account.id] ?? 0,
                failures: [
                    SessionCatalogFailure(
                        account: account,
                        message: String(localized: "Das Accountprofil ist nicht verfügbar.", bundle: .main),
                    ),
                ],
                wasApplied: false,
            )
        }
        let outcome = await refresh(now: now, sources: matchingSources)
        return AccountRefreshResult(
            account: matchingSources[0].account,
            generation: outcome.generations[account.id] ?? 0,
            failures: outcome.failures.filter { $0.account.id == account.id },
            wasApplied: outcome.appliedAccountIDs.contains(account.id),
        )
    }

    public func cachedSessions(
        forProjectAt projectURL: URL,
        metadata: [CodexThreadKey: SessionPresentationMetadata] = [:],
        now: Date = Date(),
    ) -> ProjectSessionCatalogSnapshot {
        snapshot(
            forProjectAt: projectURL,
            metadata: metadata,
            failures: [],
            usedCachedData: true,
            now: now,
        )
    }

    public func cachedSessions(
        forProjectsAt projects: [String: URL],
        metadata: [CodexThreadKey: SessionPresentationMetadata] = [:],
        confirming refresh: AccountRefreshResult,
        now: Date = Date(),
    ) -> [String: ProjectSessionCatalogSnapshot]? {
        guard refresh.wasApplied,
              refreshGenerations[refresh.account.id] == refresh.generation
        else { return nil }
        var snapshots: [String: ProjectSessionCatalogSnapshot] = [:]
        for (path, projectURL) in projects {
            snapshots[path] = snapshot(
                forProjectAt: projectURL,
                metadata: metadata,
                failures: [],
                usedCachedData: true,
                now: now,
            )
        }
        return snapshots
    }

    private func snapshot(
        forProjectAt projectURL: URL,
        metadata: [CodexThreadKey: SessionPresentationMetadata],
        failures: [SessionCatalogFailure],
        usedCachedData: Bool,
        now: Date,
    ) -> ProjectSessionCatalogSnapshot {
        let scope = ProjectSessionScope(projectURL: projectURL)
        let sessions = cache.values.flatMap { entry in
            entry.records.compactMap { record in
                reference(record, cache: entry, scope: scope, metadata: metadata)
            }
        }.sorted(by: Self.isOrderedBefore)
        return ProjectSessionCatalogSnapshot(
            sessions: sessions,
            failures: failures,
            loadedAt: cache.values.map(\.loadedAt).max() ?? now,
            usedCachedData: usedCachedData,
            sourceReferenceCount: cache.values.reduce(0) { $0 + $1.records.count },
        )
    }
}

private extension SessionCatalog {
    func hasFreshCache(at now: Date) -> Bool {
        cache.count == sources.count && cache.values.allSatisfy {
            $0.sourceAvailable && now.timeIntervalSince($0.loadedAt) < cacheLifetime
        }
    }

    private func refresh(
        now: Date,
        sources selectedSources: [any CodexSessionSource],
    ) async -> RefreshOutcome {
        var generations: [AccountID: UInt64] = [:]
        for accountID in Set(selectedSources.map(\.account.id)) {
            let generation = (refreshGenerations[accountID] ?? 0) &+ 1
            refreshGenerations[accountID] = generation
            generations[accountID] = generation
        }
        let results = await Self.load(sources: selectedSources)
        var failures: [SessionCatalogFailure] = []
        var appliedAccountIDs: Set<AccountID> = []
        for result in results {
            guard refreshGenerations[result.account.id] == generations[result.account.id] else {
                continue
            }
            appliedAccountIDs.insert(result.account.id)
            if let records = result.records {
                cache[result.account] = AccountCache(
                    account: result.account,
                    records: Array(records.prefix(maximumReferencesPerAccount)),
                    loadedAt: now,
                    sourceAvailable: true,
                )
            } else {
                let previous = cache[result.account]
                cache[result.account] = AccountCache(
                    account: result.account,
                    records: previous?.records ?? [],
                    loadedAt: now,
                    sourceAvailable: false,
                )
                failures.append(.init(
                    account: result.account,
                    message: result.error ?? String(localized: "Unbekannter Fehler", bundle: .main),
                ))
            }
        }
        return RefreshOutcome(
            generations: generations,
            appliedAccountIDs: appliedAccountIDs,
            failures: failures.sorted { $0.account.name < $1.account.name },
        )
    }

    private static func load(sources: [any CodexSessionSource]) async -> [LoadResult] {
        await withTaskGroup(of: LoadResult.self, returning: [LoadResult].self) { group in
            for source in sources {
                group.addTask { await load(source: source) }
            }
            var results: [LoadResult] = []
            for await result in group {
                results.append(result)
            }
            return results
        }
    }

    private static func load(source: any CodexSessionSource) async -> LoadResult {
        do {
            let active = try await pages(source: source, archived: false)
            let archived = try await pages(source: source, archived: true)
            let combined = active + archived
            let unique = Dictionary(combined.map { ($0.threadID, $0) }, uniquingKeysWith: { current, candidate in
                current.archived ? candidate : current
            })
            return LoadResult(account: source.account, records: Array(unique.values), error: nil)
        } catch {
            return LoadResult(account: source.account, records: nil, error: error.localizedDescription)
        }
    }

    private static func pages(
        source: any CodexSessionSource,
        archived: Bool,
    ) async throws -> [CodexSessionRecord] {
        var records: [CodexSessionRecord] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        for _ in 0 ..< 100 {
            let page = try await source.listSessions(cursor: cursor, archived: archived, limit: 100)
            records += page.sessions
            guard let next = page.nextCursor, seenCursors.insert(next).inserted else { break }
            cursor = next
        }
        return records
    }
}
