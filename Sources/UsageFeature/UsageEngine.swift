import CodexAPI
import CoreDomain
import Foundation

public struct UsageSource: Sendable {
    public let account: UsageAccount
    public let reader: any CodexUsageReading

    public init(account: UsageAccount, reader: any CodexUsageReading) {
        self.account = account
        self.reader = reader
    }
}

public actor UsageEngine {
    private struct Failure: Sendable {
        let date: Date
        let message: String
        var authenticationRequired = false
    }

    private let retryDelay: TimeInterval
    private var sources: [AccountID: UsageSource] = [:]
    private var cache: [AccountID: CodexUsageSnapshot] = [:]
    private var failures: [AccountID: Failure] = [:]
    private var invalidationRevisions: [AccountID: UInt64] = [:]

    public init(retryDelay: TimeInterval = 30) {
        self.retryDelay = retryDelay
    }

    public func replaceSources(_ newSources: [UsageSource]) {
        sources = Dictionary(uniqueKeysWithValues: newSources.map { ($0.account.id, $0) })
        cache = cache.filter { sources[$0.key] != nil }
        failures = failures.filter { sources[$0.key] != nil }
    }

    public func accounts() -> [UsageAccount] {
        sources.values.map(\.account).sorted {
            $0.alias.localizedStandardCompare($1.alias) == .orderedAscending
        }
    }

    /// A user changed display metadata for this exact source. Old in-flight reads must not
    /// republish the previous confirmation or authentication failure after the change.
    public func invalidate(accountID: AccountID) {
        cache[accountID] = nil
        failures[accountID] = nil
        invalidationRevisions[accountID, default: 0] &+= 1
    }

    public func state(
        for accountID: AccountID,
        policy: UsageRefreshPolicy,
        now: Date = Date(),
    ) async -> AccountUsageState {
        guard let source = sources[accountID] else {
            return .unavailable(message: String(
                localized: "Für diesen Account ist keine Nutzungsquelle verfügbar.",
                bundle: .main,
            ))
        }
        if policy == .ifStale, let cached = cache[accountID], now < cached.staleAt {
            return .fresh(map(cached, account: source.account))
        }
        if policy == .ifStale,
           let failure = failures[accountID],
           now.timeIntervalSince(failure.date) < retryDelay {
            if failure.authenticationRequired {
                return .authRequired(message: failure.message)
            }
            return cachedOrUnavailable(accountID: accountID, account: source.account, message: failure.message)
        }
        return await readState(accountID: accountID, source: source, now: now)
    }

    private func readState(
        accountID: AccountID, source: UsageSource, now: Date,
    ) async -> AccountUsageState {
        let revision = invalidationRevisions[accountID, default: 0]
        do {
            let value = try await source.reader.readUsage()
            guard invalidationRevisions[accountID, default: 0] == revision else {
                return await state(for: accountID, policy: .ifStale)
            }
            cache[accountID] = value
            failures[accountID] = nil
            let mapped = map(value, account: source.account)
            return mapped.isFresh(at: now) ? .fresh(mapped) : .stale(mapped)
        } catch let CodexUsageReadError.authenticationRequired(message) {
            guard invalidationRevisions[accountID, default: 0] == revision else {
                return await state(for: accountID, policy: .ifStale)
            }
            cache[accountID] = nil
            failures[accountID] = Failure(date: now, message: message, authenticationRequired: true)
            return .authRequired(message: message)
        } catch {
            guard invalidationRevisions[accountID, default: 0] == revision else {
                return await state(for: accountID, policy: .ifStale)
            }
            let message = String(
                localized: "Nutzung ist momentan nicht verfügbar: \(error.localizedDescription)",
                bundle: .main,
            )
            failures[accountID] = Failure(date: now, message: message)
            return cachedOrUnavailable(accountID: accountID, account: source.account, message: message)
        }
    }

    public func waitForEvent(for accountID: AccountID, timeout: Duration) async -> Bool {
        guard let reader = sources[accountID]?.reader else { return false }
        return await reader.waitForUsageUpdate(timeout: timeout)
    }
}

private extension UsageEngine {
    func cachedOrUnavailable(
        accountID: AccountID,
        account: UsageAccount,
        message: String,
    ) -> AccountUsageState {
        guard let cached = cache[accountID] else { return .unavailable(message: message) }
        return .stale(map(cached, account: account))
    }

    func map(_ value: CodexUsageSnapshot, account: UsageAccount) -> AccountUsageSnapshot {
        AccountUsageSnapshot(
            account: account,
            limitName: value.limitName,
            plan: value.plan,
            primary: value.primary.map(window),
            secondary: value.secondary.map(window),
            source: value.source,
            fetchedAt: value.fetchedAt,
            staleAt: value.staleAt,
            creditBalance: value.creditBalance,
            codexCredits: value.codexCredits,
            spendControlReached: value.spendControlReached,
            ordinaryUsageAllowed: value.ordinaryUsageAllowed,
            providerAccountID: value.providerAccountID,
            rateLimitReachedType: value.rateLimitReachedType,
            extraWindows: value.extraWindows.map {
                LabeledUsageWindow(
                    label: $0.label, window: window($0.window),
                    countsAsPlanLimit: $0.countsAsPlanLimit,
                )
            },
        )
    }

    func window(_ value: CodexUsageWindow) -> UsageWindow {
        UsageWindow(
            usedPercent: value.usedPercent,
            durationMinutes: value.windowDurationMinutes,
            resetsAt: value.resetsAt,
        )
    }
}
