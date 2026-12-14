import CodexAPI
import CoreDomain
import Foundation
import Observation

@MainActor
@Observable
public final class OrchestrationQuotaCoordinator {
    public internal(set) var quotaStatuses: [AccountID: OrchestrationQuotaStatus] = [:]
    /// The coordinator account answered HTTP 429 at this time: assessments wait out the backoff on
    /// that account while the app moves the coordinator to an account with quota.
    public internal(set) var rateLimited: OrchestrationRateLimit?

    let runtime: any OrchestrationRuntime
    let quotaReader: (any OrchestrationQuotaReading)?

    @ObservationIgnored var quotaTasks: [AccountID: Task<Void, Never>] = [:]
    @ObservationIgnored var quotaPausing = Set<OrchestrationSessionIdentity>()
    @ObservationIgnored var accountWorkProtectionIsExternal = false
    /// Model lists per account for automatic model choice, read at most every ten minutes.
    @ObservationIgnored var modelOptionCache: [AccountID: (readAt: Date, options: [String])] = [:]

    static let modelOptionCacheTTL: TimeInterval = 600
    /// Assessments on a rate-limited coordinator account wait this long; another account does not.
    nonisolated static let rateLimitBackoff: TimeInterval = 5 * 60

    public init(runtime: any OrchestrationRuntime, quotaReader: (any OrchestrationQuotaReading)? = nil) {
        self.runtime = runtime
        self.quotaReader = quotaReader
    }

    nonisolated static func rateLimitBackoffHolds(
        _ limited: OrchestrationRateLimit?,
        accountID: AccountID,
        claude: Bool,
        now: Date,
    ) -> Bool {
        guard let limited, limited.accountID == accountID, limited.claude == claude else { return false }
        return now.timeIntervalSince(limited.at) < rateLimitBackoff
    }

    func recordRateLimit(accountID: AccountID, claude: Bool, at date: Date = Date()) {
        rateLimited = .init(accountID: accountID, claude: claude, at: date)
    }

    /// A coordinator that moved to another account no longer waits for the old one's backoff.
    public func clearRateLimit() {
        rateLimited = nil
    }

    public func stopMonitoring() {
        quotaTasks.values.forEach { $0.cancel() }
        quotaTasks = [:]
    }

    func startMonitoring(
        reserves: [OrchestrationAccountReserve],
        workAllowed: Bool,
        onTick: @escaping @MainActor (OrchestrationAccountReserve) async -> Void,
    ) {
        stopMonitoring()
        guard workAllowed else { return }
        let reserveAccountIDs = Set(reserves.map(\.accountID))
        quotaStatuses = quotaStatuses.filter { reserveAccountIDs.contains($0.key) }
        for reserve in reserves {
            quotaTasks[reserve.accountID] = Task { [weak self] in
                // Abfrageschleife: Ereignis mit Rückfall; der Takt ist nur das Sicherheitsnetz, in Ruhe gering.
                while !Task.isCancelled {
                    guard let self else { return }
                    await onTick(reserve)
                    guard !Task.isCancelled else { return }
                    let clock = ContinuousClock()
                    let started = clock.now
                    let received = await quotaReader?.waitForQuotaEvent(
                        accountID: reserve.accountID, timeout: .seconds(60),
                    ) ?? false
                    // A missing event source may return immediately; never poll it in a tight loop.
                    try? await clock.sleep(until: started.advanced(by: .seconds(received ? 5 : 60)))
                }
            }
        }
    }

    func readQuota(_ reserve: OrchestrationAccountReserve, force: Bool) async -> OrchestrationQuotaStatus {
        await quotaReader?.quotaStatus(accountID: reserve.accountID, force: force) ?? .unavailable(String(
            localized: "Für die Kontingentreserve ist keine Nutzungsquelle verbunden.", bundle: .main,
        ))
    }

    func quotaAllows(
        _ accountID: AccountID,
        currentReserves: @MainActor () -> [OrchestrationAccountReserve]?,
    ) async -> Bool {
        guard let reserve = currentReserves()?.first(where: { $0.accountID == accountID }) else {
            return true
        }
        let status = await readQuota(reserve, force: true)
        guard currentReserves()?.contains(reserve) == true else { return false }
        quotaStatuses[accountID] = status
        return status.permits(reserve)
    }

    func coordinatorQuotaAllows(
        _ accountID: AccountID,
        usesClaudeCoordinator: Bool,
        currentReserves: @MainActor () -> [OrchestrationAccountReserve]?,
    ) async -> Bool {
        guard !usesClaudeCoordinator,
              let reserve = currentReserves()?.first(where: { $0.accountID == accountID }) else {
            return true
        }
        let control = controlReserve(from: reserve)
        let status = await readQuota(control, force: true)
        guard currentReserves()?.contains(reserve) == true else { return false }
        quotaStatuses[accountID] = status
        return status.permits(control)
    }

    func routineQuotaAllows(
        _ accountID: AccountID,
        usesClaudeCoordinator: Bool,
        currentReserves: @MainActor () -> [OrchestrationAccountReserve]?,
    ) async -> Bool {
        if usesClaudeCoordinator {
            return true
        }
        return await quotaAllows(accountID, currentReserves: currentReserves)
    }

    func requireControlQuotaAvailable(
        _ accountID: AccountID,
        reserves: [OrchestrationAccountReserve]?,
    ) throws {
        guard let reserve = reserves?.first(where: { $0.accountID == accountID }) else { return }
        guard quotaStatuses[accountID]?.permits(controlReserve(from: reserve)) == true else {
            throw OrchestrationError.quotaRestricted
        }
    }

    func requireQuotaAvailable(
        _ accountID: AccountID,
        reserves: [OrchestrationAccountReserve]?,
    ) throws {
        guard let reserve = reserves?.first(where: { $0.accountID == accountID }) else {
            return
        }
        guard quotaStatuses[accountID]?.permits(reserve) == true else {
            throw OrchestrationError.quotaRestricted
        }
    }

    func controlReserve(from reserve: OrchestrationAccountReserve) -> OrchestrationAccountReserve {
        .init(
            accountID: reserve.accountID,
            remainingPercent: 0,
            allowsExistingCredits: reserve.allowsExistingCredits == true,
        )
    }

    func checkAndProtectQuota(
        _ reserve: OrchestrationAccountReserve,
        force: Bool,
        protectWork: Bool = false,
        currentReserves: @MainActor () -> [OrchestrationAccountReserve]?,
        onPermits: @MainActor (AccountID) async -> Void,
        onDenied: @MainActor (OrchestrationAccountReserve, OrchestrationQuotaStatus) async -> Void,
    ) async {
        let status = await readQuota(reserve, force: force)
        guard !Task.isCancelled, currentReserves()?.contains(reserve) == true else { return }
        quotaStatuses[reserve.accountID] = status
        guard !accountWorkProtectionIsExternal || protectWork else { return }
        guard !status.permits(reserve) else {
            await onPermits(reserve.accountID)
            return
        }
        await onDenied(reserve, status)
    }

    func automaticModelOptions(
        for accounts: Set<AccountID>,
        now: Date = Date(),
        bindHistory: @MainActor (AccountID) async throws -> Void,
    ) async -> [AccountID: [String]] {
        var result: [AccountID: [String]] = [:]
        for accountID in accounts {
            if let cached = modelOptionCache[accountID],
               now.timeIntervalSince(cached.readAt) < Self.modelOptionCacheTTL {
                result[accountID] = cached.options
                continue
            }
            let models: [CodexModelOption]
            do {
                try await bindHistory(accountID)
                models = try await runtime.models(accountID: accountID)
            } catch { continue }
            let options = models.filter { !$0.hidden }.prefix(8).map { model in
                "\(model.model): " + model.reasoningOptions.map(\.effort).joined(separator: "|")
            }
            modelOptionCache[accountID] = (now, Array(options))
            result[accountID] = Array(options)
        }
        return result
    }

    func beginPausing(_ identity: OrchestrationSessionIdentity) -> Bool {
        quotaPausing.insert(identity).inserted
    }

    func endPausing(_ identity: OrchestrationSessionIdentity) {
        quotaPausing.remove(identity)
    }
}
