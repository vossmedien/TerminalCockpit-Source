import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature

/// What holds an OpenCode coordinator (TC#151 review). Its account has two routes: the console's
/// allowance is the Go plan's and holds the Go route only (lead decision 10.11.2026,
/// `openCodeRegistryAccount`); the free models are held by the account's observed limit
/// (`OpenCodeFreeLimitState`), for which the provider reports no stand. The coordinator is judged by
/// the route its own model runs on, never by the other one.
extension CockpitCoordinatorQuotaSwitch {
    /// The route an OpenCode coordinator spends: its Go plan (`opencode-go/`) or the free models, and
    /// whether the account's observed free limit holds it now.
    struct OpenCodeRoute: Equatable {
        let go: Bool
        let freeLimited: Bool

        init(model: String, freeLimited: Bool) {
            go = model.hasPrefix("opencode-go/")
            self.freeLimited = freeLimited
        }
    }

    /// What the coordinator's account says now: the rest a threshold compares, whether it holds the
    /// coordinator, and whether that verdict rests on evidence (without it an episode stays open).
    struct Reading: Equatable {
        let remaining: Double?
        let held: Bool
        let known: Bool
    }

    /// A Go coordinator is held at its account's own reserve; a free one only by the free limit, so a
    /// used-up Go allowance neither holds it nor moves it early. A fresh 429 holds either: it is the limit
    /// itself. The free route's verdict is always known (its limit window is a stored fact), so its episode
    /// ends once the window is over, without a Go reading it will never get.
    nonisolated static func openCodeReading(
        _ route: OpenCodeRoute, goRemaining: Double?, reserve: Int, limitedAt: Date?, now: Date,
    ) -> Reading {
        let fresh = limitedAt.map { now.timeIntervalSince($0) < rateLimitFreshness } ?? false
        guard route.go else {
            return Reading(remaining: nil, held: fresh || route.freeLimited, known: true)
        }
        return Reading(
            remaining: goRemaining,
            held: fresh || CockpitAccountFallbackGroups.reachedReserve(remaining: goRemaining, reserve: reserve),
            known: goRemaining != nil,
        )
    }

    /// Whether the coordinator's 429 at `date` is written as the account's free limit now. The controller
    /// keeps its 429 until a switch, so every pass sees the same one: it is written while fresh and only
    /// where it extends the stored window, never shortening a later limit a worker recorded (review).
    nonisolated static func notesFreeLimit(at date: Date, stored: Date?, now: Date) -> Bool {
        now.timeIntervalSince(date) < rateLimitFreshness
            && (stored ?? .distantPast) < date.addingTimeInterval(OpenCodeFreeLimitState.window)
    }
}

extension CockpitRootView {
    /// The reserve of the one list that keeps the account (Claude, OpenCode or the managed profiles);
    /// account IDs are unique across the lists. An OpenCode account's reserve read 0 before (TC#151).
    nonisolated static func ownReserve(
        claude: Int?, openCode: Int?, antigravity: Int? = nil, managed: Int?,
    ) -> Int {
        claude ?? openCode ?? antigravity ?? managed ?? 0
    }

    /// The coordinator's account reading: an OpenCode account by its coordinator's route, every other one
    /// by its rest, its work reserve and its exhausted quota, as before.
    func coordinatorQuotaReading(_ source: AccountID) -> CockpitCoordinatorQuotaSwitch.Reading {
        let remaining = fallbackRemaining(source)
        if let route = coordinatorOpenCodeRoute(source) {
            return CockpitCoordinatorQuotaSwitch.openCodeReading(
                route, goRemaining: remaining, reserve: fallbackReserve(source),
                limitedAt: CockpitCoordinatorQuotaSwitch.limited[source], now: Date(),
            )
        }
        return .init(
            remaining: remaining,
            held: CockpitAccountWorkReserve.shared.blocked[source] != nil || sourceQuotaIsExhausted(source),
            known: remaining != nil,
        )
    }

    /// An OpenCode coordinator's 429 on the free route is that account's free limit: recorded like a
    /// worker's (`OpenCodeFreeLimitState`), it holds the coordinator for the limit's window, not only for
    /// the 429's freshness, so the held notice shows once per window instead of after every retry.
    func noteCoordinatorFreeLimit(_ source: AccountID, at date: Date) {
        let now = Date()
        guard let route = coordinatorOpenCodeRoute(source), !route.go,
              CockpitCoordinatorQuotaSwitch.notesFreeLimit(
                  at: date, stored: AccountInfoAdapters.openCodeFreeLimitUntil(source, now: now), now: now,
              ) else { return }
        OpenCodeFreeLimitState.noteLimit(account: source, now: date)
    }

    /// When the route that holds an OpenCode coordinator is free again: the latest reset among the Go
    /// windows at or below the account's reserve, or the free limit's end; nil for any other account.
    func openCodeCoordinatorBlockedUntil(_ source: AccountID) -> Date?? {
        guard let route = coordinatorOpenCodeRoute(source) else { return nil }
        let now = Date()
        guard route.go else { return AccountInfoAdapters.openCodeFreeLimitUntil(source, now: now) }
        let reserve = Double(fallbackReserve(source))
        return Self.quotaWindows(usageController.state(for: source), now: now)
            .filter { $0.remainingPercent <= reserve }.compactMap(\.resetsAt).max()
    }

    private func coordinatorOpenCodeRoute(_ source: AccountID) -> CockpitCoordinatorQuotaSwitch.OpenCodeRoute? {
        guard OpenCodeSessionSupport.isOpenCodeAccount(source) else { return nil }
        return .init(
            model: orchestration?.state.settings.modelStrategy.selection?.model ?? "",
            freeLimited: OpenCodeFreeLimitState.isLimited(account: source),
        )
    }
}
