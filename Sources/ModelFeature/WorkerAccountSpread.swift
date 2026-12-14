import CoreDomain
import Foundation

/// Routine and demanding work is spread over every account with quota, whatever its provider (user
/// decision 16.11.2026: "nicht auf einen Anbieter festlegen, sondern auf die verfügbaren Accounts mit
/// Kontingent"; finding: 66 workers on one account, its five-hour window at 95 % after about an hour).
/// Each account offers its best model for the class (`WorkerModelSelector.choose` on that account alone,
/// so a top model wins for demanding work while its own week lasts). The accounts are then ranked like
/// the balancer ranks them (`AccountBalancer.Standing`); at equal rank the one with the most rest per
/// session wins, so the next worker goes where the most quota is left for it.
/// No number of sessions per account limits the choice (user decision 17.11.2026): only the quota, the
/// reserve, credits and the native spend limit decide.
public enum WorkerAccountSpread {
    /// The account and model for one more worker of the class, or none. `loads` counts the sessions
    /// running on each account, `minimum` is the class's admission minimum in percent, which every window
    /// holding the model must leave (five hours, week, the model's own week). API-billed accounts never
    /// qualify (`AccountBalancer.rank`); `preferred` (the lead's or project's account) only breaks ties.
    public static func choose(
        _ taskClass: DelegationTaskClass, models: [RegistryModel], accounts: [RegistryAccount],
        loads: [AccountID: Int], minimum: Double, learning: ModelCapabilityLearning, policy: WorkerModelPolicy,
        preferred: Set<AccountID> = [], now: Date,
    ) -> WorkerModelDecision {
        var offers: [Offer] = []
        for account in accounts {
            let load = loads[account.id] ?? 0
            let admitted = models.filter { model in
                ModelAvailability.remaining(account, model: model.id, now: now).map { $0 >= minimum } ?? true
            }
            guard let choice = WorkerModelSelector.choose(
                taskClass, models: admitted, accounts: [account], learning: learning, policy: policy, now: now,
            ).choice else { continue }
            let ranked = AccountBalancer.ranked(account, model: choice.model.id, now: now)
            offers.append(.init(choice: choice, ranked: ranked, load: load))
        }
        let ordered = offers.sorted { precedes($0, $1, preferred: preferred) }
        return .init(choice: ordered.first?.choice, log: log(taskClass, ordered: ordered))
    }

    struct Offer {
        let choice: WorkerModelChoice
        let ranked: AccountBalancer.Ranked
        let load: Int

        /// The rest above the reserve each session would have with one more; unconfirmed counts as full.
        var share: Double {
            (ranked.headroom ?? 100) / Double(load + 1)
        }
    }

    static func precedes(_ lhs: Offer, _ rhs: Offer, preferred: Set<AccountID>) -> Bool {
        if lhs.ranked.standing != rhs.ranked.standing {
            return lhs.ranked.standing < rhs.ranked.standing
        }
        if lhs.share != rhs.share {
            return lhs.share > rhs.share
        }
        let (left, right) = (preferred.contains(lhs.choice.account), preferred.contains(rhs.choice.account))
        if left != right {
            return left
        }
        if lhs.choice.value != rhs.choice.value {
            return lhs.choice.value > rhs.choice.value
        }
        return lhs.choice.accountAlias < rhs.choice.accountAlias
    }

    private static func log(_ taskClass: DelegationTaskClass, ordered: [Offer]) -> String {
        let chosen = ordered.first.map {
            "chose \($0.choice.model.key) on \($0.choice.accountAlias) rest/session \(Int($0.share)) load \($0.load)"
        } ?? "no candidate"
        let others = ordered.dropFirst().prefix(5).map {
            "\($0.choice.accountAlias) \($0.choice.model.key) \(Int($0.share))"
        }
        return (["class \(taskClass.rawValue) spread", chosen]
            + (others.isEmpty ? [] : ["set aside: " + others.joined(separator: "; ")])).joined(separator: " | ")
    }
}
