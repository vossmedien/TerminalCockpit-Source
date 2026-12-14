import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature

/// The two rules of the automatic worker account choice: what it may take, and who takes first.
///
/// An account billed per use (a Claude API account, an OpenAI API key, Amazon Bedrock, a
/// provider-managed key) is never chosen automatically; only a request that names it runs there (user
/// decisions 17.10., 27.10. and 17.11.2026). The quota spread, the model register, the Codex class
/// fallback and the balancer take their candidates from `automaticCandidates`.
///
/// Among the orders whose planning is under way, the one of a higher project takes its account first
/// (user decision 17.11.2026): a lower project's choice counts each of them as one more session on the
/// account it would be given now, and so gets the account that is left. Nobody waits for that, no number
/// of sessions decides, and a running session is never moved.
@MainActor
enum CockpitAccountSelection {
    /// An order whose planning is under way and that has no account yet.
    struct Order: Equatable {
        let level: ProjectPriority
        /// The provider the order names; nil: every provider.
        let provider: String?
        let since: Date
    }

    /// By delegation ID. An order that names its account takes no automatic choice and is never listed.
    static var undecided: [String: Order] = [:]
    /// How long a listed order counts: as long as a plan's own choice does (`CockpitWorkerPlans.lifetime`).
    nonisolated static let lifetime: TimeInterval = 600

    /// Switch for #313/#314: Claude models over an Antigravity account ("Google AI") start without a native
    /// thread and never report (dead tiles #288, #233; projectx 8aebfa69, e7897941). While true, no
    /// automatic choice (quota spread, register, balancer) offers them; Gemini over Antigravity stays
    /// eligible and a named model with `model_reason` never passes here. Set it to false once a start
    /// with a thread is proven; the provider itself stays.
    nonisolated static let blocksAntigravityClaude = true

    /// The accounts an automatic choice may rank: never one billed per use, and an Antigravity account
    /// without its Claude models while `blocks` holds (`blocksAntigravityClaude`).
    nonisolated static func automaticCandidates(
        _ accounts: [RegistryAccount], billsPerUse: (AccountID) -> Bool,
        blocksAntigravityClaude blocks: Bool = Self.blocksAntigravityClaude,
    ) -> [RegistryAccount] {
        accounts.filter { !$0.isAPI && !billsPerUse($0.id) }.map { account in
            guard blocks, account.provider == WorkerProvider.antigravity.rawValue else { return account }
            return account.offering(account.models.filter { !$0.lowercased().contains("claude") })
        }
    }

    /// The orders that choose before `delegation`: those of a higher project, the highest first. A
    /// `settled` one already counts as load of its account (a pending approval) and is not asked again;
    /// one listed for `lifetime` hangs in its planning and counts no more.
    nonisolated static func ahead(
        of delegation: String, level: ProjectPriority, among undecided: [String: Order], settled: Set<String>,
        now: Date,
    ) -> [Order] {
        let higher = undecided.filter { id, order in
            id != delegation && order.level > level && !settled.contains(id)
                && now.timeIntervalSince(order.since) < lifetime
        }
        return higher.sorted { $0.value.level == $1.value.level ? $0.key < $1.key : $0.value.level > $1.value.level }
            .map(\.value)
    }

    /// The choice among `accounts` once the orders `ahead` have theirs: each takes the account `choose`
    /// gives it among its own provider's accounts, which then carries one more session.
    nonisolated static func choice(
        after ahead: [Order], accounts: [RegistryAccount], loads: [AccountID: Int],
        choose: ([RegistryAccount], [AccountID: Int]) -> WorkerModelDecision,
    ) -> WorkerModelDecision {
        var loads = loads
        for order in ahead {
            let own = accounts.filter { order.provider == nil || $0.provider == order.provider }
            guard let account = choose(own, loads).choice?.account else { continue }
            loads[account, default: 0] += 1
        }
        return choose(accounts, loads)
    }
}

extension CockpitRootView {
    /// `accounts` without those billed per use, as every automatic worker route asks.
    func automaticCandidates(_ accounts: [RegistryAccount]) -> [RegistryAccount] {
        CockpitAccountSelection.automaticCandidates(accounts, billsPerUse: accountBillsPerUse)
    }

    /// Lists `request` for as long as its planning runs without an account: its route's choice
    /// (`CockpitWorkerPlans.note`), its launch or the end of its planning takes it off again. A request
    /// for a provider the routes do not serve takes no account from them and is not listed.
    func beginAccountChoice(_ request: DelegationRequest) {
        guard request.account == nil, let provider = Self.registryProviderFilter(request.provider) else { return }
        CockpitAccountSelection.undecided[request.id] = .init(
            level: projectPriority(of: request), provider: provider, since: Date(),
        )
    }

    /// The quota spread's choice for `delegation`, made after the orders of higher projects that have not
    /// chosen yet. `choose` is the spread on given accounts and loads.
    func spreadChoice(
        delegation: String, project: ProjectID, accounts: [RegistryAccount],
        choose: ([RegistryAccount], [AccountID: Int]) -> WorkerModelDecision,
    ) -> WorkerModelDecision {
        let ahead = CockpitAccountSelection.ahead(
            of: delegation, level: CockpitProjectPriorityStore.priority(for: project),
            among: CockpitAccountSelection.undecided, settled: Set(CockpitWorkerLinks.shared.approvals.map(\.id)),
            now: Date(),
        )
        if !ahead.isEmpty {
            CockpitOrchestrationLog.logger.notice(
                "delegation \(delegation, privacy: .public): \(ahead.count) order(s) of higher projects choose first",
            )
        }
        return CockpitAccountSelection.choice(
            after: ahead, accounts: accounts, loads: automaticAccountLoads(), choose: choose,
        )
    }
}
