import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

/// Routine and demanding work goes to the account with the most quota left per session, whatever its
/// provider (user decision 16.11.2026, TC#115; replaces "routine and demanding stay on Claude" of
/// 26.10.2026). Candidates: every Claude subscription, every Codex subscription above its reserve and
/// every OpenCode account with an open Go route, each with its best model for the class
/// (`WorkerAccountSpread`). Accounts billed per use and providers that run only when named never
/// qualify; a named account keeps the exact path, a named provider limits the candidates to it, a
/// justified model never reaches this route. Without a candidate the earlier routes decide as before.
extension WorkerTaskClassRouting {
    static func spreadsByQuota(_ taskClass: DelegationTaskClass?) -> Bool {
        taskClass == .routine || taskClass == .demanding
    }

    /// The OpenCode Go model as a candidate: only for a class OpenCode is switched on for
    /// (`FreeWorkerModelChoice.Enabled`, the register's word that it suffices there: `routine`, never
    /// `demanding`), never in a customer project and never plan-first (`requireNoPlan`). It enters at the
    /// class's required tier, so quota alone decides between it and the other accounts.
    static func goCandidate(
        _ taskClass: DelegationTaskClass, policy: WorkerModelPolicy, planFirst: Bool?, workersEnabled: Bool,
        enabled: FreeWorkerModelChoice.Enabled = .current, now: Date,
    ) -> RegistryModel? {
        guard workersEnabled, !policy.isCustomerProject, planFirst != true,
              enabled.classes.contains(taskClass.rawValue) else { return nil }
        return RegistryModel(
            provider: WorkerProvider.opencode.rawValue, id: OpenCodeWorkerRouting.goModel,
            displayName: OpenCodeWorkerRouting.goModel,
            priorTier: WorkerModelSelector.requiredTier(taskClass, policy: policy), seen: now,
        )
    }

    /// The spread's candidates without the occupied OpenCode accounts; other providers stay untouched.
    static func skippingOccupiedOpenCode(
        _ accounts: [RegistryAccount], occupied: Set<AccountID>,
    ) -> [RegistryAccount] {
        accounts.filter { $0.provider != WorkerProvider.opencode.rawValue || !occupied.contains($0.id) }
    }

    /// A worker counts from its start for this long, until its first turn shows as activity.
    static let startGrace: TimeInterval = 180

    /// Whether a running session counts as load of its account: it is in a turn or has background work,
    /// or it is a worker that started within `startGrace` and has not reported.
    static func drawsQuota(busy: Bool, workerStarted: Date?, now: Date) -> Bool {
        busy || workerStarted.map { (0 ..< startGrace).contains(now.timeIntervalSince($0)) } == true
    }
}

/// The accounts chosen for delegations whose planning is under way. Planning runs concurrently per
/// request and suspends between its choice and the approval that counts as load, so a burst would send
/// every worker to the same account (review TC#115). The entry goes when the worker launches, when its
/// route fails, or after `lifetime`.
@MainActor
enum CockpitWorkerPlans {
    static let lifetime: TimeInterval = 600
    static var chosen: [String: (account: AccountID, at: Date)] = [:]

    static func note(_ delegation: String, account: AccountID, now: Date = Date()) {
        chosen[delegation] = (account, now)
        // It has its account: no lower project's choice sets one aside for it any more.
        CockpitAccountSelection.undecided[delegation] = nil
    }

    /// The launch takes over from the plan: from here the start itself counts as the account's load.
    static func launch(_ delegation: String, tile: SessionID, on account: AccountID) {
        CockpitAccountWorkReserve.shared.automaticStarts[tile] = account
        chosen[delegation] = nil
        CockpitAccountSelection.undecided[delegation] = nil
    }

    static func live(now: Date = Date()) -> [String: AccountID] {
        chosen = chosen.filter { now.timeIntervalSince($0.value.at) < lifetime }
        return chosen.mapValues(\.account)
    }
}

extension CockpitRootView {
    func quotaSpreadRoute(
        _ request: DelegationRequest, project: PersistedProject, jev: DelegationTaskClass?,
    ) -> RegistryWorkerRoute? {
        // A request planned again never counts its own earlier choice as load.
        CockpitWorkerPlans.chosen[request.id] = nil
        guard request.account == nil, request.model == nil,
              let filter = Self.registryProviderFilter(request.provider) else { return nil }
        let (taskClass, source) = WorkerTaskClassRouting.effectiveClass(
            explicit: false, jev: jev, lead: request.taskClass,
        )
        guard let taskClass, WorkerTaskClassRouting.spreadsByQuota(taskClass) else { return nil }
        let (now, registry) = (Date(), CockpitModelRegistry.shared)
        var policy = CockpitModelRegistry.basePolicy
        policy.isCustomerProject = CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings)
        policy.provider = filter
        let go = WorkerTaskClassRouting.goCandidate(
            taskClass, policy: policy, planFirst: request.planFirst,
            workersEnabled: OpenCodeSessionSupport.workersEnabled, now: now,
        )
        let minimum = classAdmissionMinimum(taskClass)
        let parent = orchestration?.projectLead(for: project.id).flatMap(projectLeadSession)
        // The project's, lead's or coordinator's account no longer binds the class; it breaks ties.
        let bound = automaticWorkerAccount(provider: filter, projectID: project.id, parent: parent)
        let accounts = spreadAccounts(named: filter, minimum: minimum, go: go, now: now)
        // The orders of higher projects that have no account yet choose first (`spreadChoice`).
        let decision = spreadChoice(delegation: request.id, project: project.id, accounts: accounts) {
            WorkerAccountSpread.choose(
                taskClass, models: registry.registry.models + [go].compactMap(\.self), accounts: $0,
                loads: $1, minimum: Double(minimum), learning: registry.learning, policy: policy,
                preferred: Set([bound].compactMap(\.self)), now: now,
            )
        }
        registry.record(decision, delegation: request.id)
        guard let choice = decision.choice, let provider = WorkerProvider(rawValue: choice.model.provider) else {
            return nil
        }
        CockpitWorkerPlans.note(request.id, account: choice.account)
        let effort = provider == .opencode ? OpenCodeSessionSupport.effort : choice.effort
        let selection = SessionModelSelection(model: choice.model.id, reasoningEffort: effort)
        let rest = choice.remaining.map { ", Rest \(Int($0)) %" } ?? ""
        let note = "Aufgabenklasse \(taskClass.rawValue): nach Restkontingent \(choice.model.key) auf "
            + "\(choice.accountAlias)\(rest) (Verteilung über Anbieter und Konten, 16.11.2026)."
        return .init(
            provider: provider, account: choice.account, selection: selection,
            routing: .init(taskClass: taskClass, source: source, selection: selection, note: note), spread: true,
        )
    }

    /// The accounts the spread may use: those the start admission takes for the class (fresh quota over
    /// its minimum and credit), never one billed per use, never a provider that
    /// runs only when named. An OpenCode account qualifies with its Go route open and then offers the Go
    /// model alone; its free models are not quota and stay with the OpenCode route.
    private func spreadAccounts(
        named: String?, minimum: Int, go: RegistryModel?, now: Date,
    ) -> [RegistryAccount] {
        let accounts = WorkerTaskClassRouting.skippingOccupiedOpenCode(
            automaticCandidates(registryAccounts(now: now)), occupied: openCodeSpreadOccupied(),
        )
        return accounts.compactMap { account in
            guard AutomaticWorkerProviders.admits(account.provider, named: named),
                  named.map({ $0 == account.provider }) ?? true,
                  automaticAccountWorkRefusal(account.id, minimum: minimum) == nil else { return nil }
            guard account.provider == WorkerProvider.opencode.rawValue else { return account }
            guard let go, OpenCodeWorkTargets.shared.isWorkTarget(account.id),
                  openCodeGoRouteOpen(account.id, now: now) else { return nil }
            return account.offering([go.id])
        }
    }

    /// OpenCode accounts the spread passes over: a running service, a start in progress or a plan under
    /// way already holds them (one service per account), so the spread takes a free account instead of
    /// choosing one the start admission would refuse.
    private func openCodeSpreadOccupied() -> Set<AccountID> {
        openCodeOccupiedAccounts().union(CockpitWorkerPlans.live().values)
    }

    /// The sessions on each account that draw on its quota now: those in a turn or with background work,
    /// workers started a moment ago, automatic starts still launching, planned workers that wait for
    /// their approval and the choices of plans under way (`CockpitWorkerPlans`). An open tile that rests,
    /// waits for the user or sleeps spends nothing and adds no load.
    func automaticAccountLoads() -> [AccountID: Int] {
        var sessions: [AccountID: Set<String>] = [:]
        let now = Date()
        let snapshots = orchestration?.nativeDisplaySnapshots(observedAfter: now.addingTimeInterval(-90)) ?? [:]
        for session in workspaceSessions where runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            let link = CockpitWorkerLinks.shared.links[session.id]
            guard WorkerTaskClassRouting.drawsQuota(
                busy: sidebarActivity(for: session, snapshots: snapshots, decisions: []).isBusy,
                workerStarted: link?.reported == false ? link?.startedAt : nil, now: now,
            ) else { continue }
            sessions[session.accountID, default: []].insert(session.id.rawValue.uuidString)
        }
        for (session, account) in CockpitAccountWorkReserve.shared.automaticStarts {
            sessions[account, default: []].insert(session.rawValue.uuidString)
        }
        for pending in CockpitWorkerLinks.shared.approvals {
            guard let account = pending.action.account.flatMap(UUID.init(uuidString:)) else { continue }
            sessions[AccountID(rawValue: account), default: []].insert(pending.id)
        }
        for (delegation, account) in CockpitWorkerPlans.live() {
            sessions[account, default: []].insert(delegation)
        }
        return sessions.mapValues(\.count)
    }
}
