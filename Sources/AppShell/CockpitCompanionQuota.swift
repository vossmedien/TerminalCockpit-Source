import CoreDomain
import Foundation
import UsageFeature

/// Display the selected coordinator's current plan window, independently of work reserves.
enum CockpitCompanionQuota {
    static func remaining(accountID: AccountID?, state: AccountUsageState?, now: Date) -> Double? {
        guard let accountID, let state, case let .fresh(snapshot) = state,
              snapshot.account.id == accountID, snapshot.fetchedAt <= now, snapshot.isFresh(at: now),
              let remaining = snapshot.remainingPercent(at: now), remaining.isFinite,
              (0 ... 100).contains(remaining) else { return nil }
        return remaining / 100
    }
}
