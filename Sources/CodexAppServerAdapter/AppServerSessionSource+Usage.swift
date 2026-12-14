import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation

public extension AppServerSessionSource {
    func readUsage() async throws -> CodexUsageSnapshot {
        let timestamped = try await appServerConnection().readRateLimits()
        // This compatibility snapshot is the documented primary/secondary window pair.
        // Multi-bucket entries may intentionally expose only one metered window.
        let value = timestamped.value.rateLimits
        return CodexUsageSnapshot(
            limitName: value.limitName,
            plan: value.planType,
            primary: value.primary.map(mapWindow),
            secondary: value.secondary.map(mapWindow),
            source: timestamped.source,
            fetchedAt: timestamped.fetchedAt,
            staleAt: timestamped.staleAt,
            codexCredits: value.credits.map {
                CodexUsageCredits(hasCredits: $0.hasCredits, unlimited: $0.unlimited, balance: $0.balance)
            },
            spendControlReached: value.spendControlReached,
            ordinaryUsageAllowed: timestamped.value.ordinaryUsageAllowed,
            providerAccountID: timestamped.value.accountId,
            rateLimitReachedType: value.rateLimitReachedType,
        )
    }

    func waitForUsageUpdate(timeout: Duration) async -> Bool {
        guard let client = try? await appServerConnection() else { return false }
        return await client.waitForRateLimitsUpdate(timeout: timeout)
    }
}

private func mapWindow(_ value: RateLimitWindow) -> CodexUsageWindow {
    CodexUsageWindow(
        usedPercent: value.usedPercent,
        windowDurationMinutes: value.windowDurationMins,
        resetsAt: value.resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
    )
}
