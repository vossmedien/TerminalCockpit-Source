import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import ProjectFeature
import TerminalAPI
import UsageFeature

extension CockpitRootView {
    /// Notes the reporting worker's cost on its delegation receipt (D5) and returns the receipt with
    /// it. File work and the full Codex turn count run off the main thread.
    func recordDelegationCost(
        _ report: SessionTokenReport?, session: WorkspaceSession, link: WorkerLink,
    ) async -> ExternalDelegationReceipt? {
        // A report is the existing delegation observation that runs after load; it settles stale intakes once.
        Task { await reconcileDecidedDelegationIntakes() }
        let isClaude = session.isClaudeSession
        var turns = report?.turns
        if !isClaude, !session.isOpenCodeSession,
           let thread = session.threadID, let home = codexHome(of: session) {
            turns = await SessionTokenLedger.shared.codexTurns(threadID: thread, codexHome: home)
        }
        // D2 starts every Claude worker with the compact profile when one exists; Codex keeps the global rules.
        let profile: ExternalDelegationReceipt.Cost.ContextProfile? = session.isOpenCodeSession ? nil
            : isClaude && ClaudeWorkerRules.profile != nil ? .slim : .global
        var cost = ExternalDelegationReceipt.Cost(
            usage: report?.usage, model: report?.model, turns: turns,
            wallSeconds: Int(Date().timeIntervalSince(link.startedAt).rounded()), contextProfile: profile,
        )
        if session.isOpenCodeSession, var measured = await openCodeDelegationCost(session) {
            measured.wallSeconds = cost.wallSeconds
            cost = measured
        }
        let (inbox, id) = (DelegationInbox.standard, link.delegationID)
        let measurement = cost
        return await Task.detached(priority: .utility) {
            guard inbox.noteSessionCost(id: id, cost: measurement) else { return nil as ExternalDelegationReceipt? }
            return inbox.sessionReceipt(id: id)
        }.value
    }

    /// Reads through the reporting tile's own running service. Nil while that service does not run, since
    /// the read would start one (F2): the receipt then keeps the cost the report itself carried.
    func openCodeDelegationCost(_ session: WorkspaceSession) async -> ExternalDelegationReceipt.Cost? {
        guard session.threadID != nil,
              let lookup = try? await openCodeTileLookup(session) else { return nil }
        return await openCodeDelegationCost(session, lookup: lookup)
    }

    func openCodeDelegationCost(
        _ session: WorkspaceSession, lookup: TerminalLaunchConfiguration,
    ) async -> ExternalDelegationReceipt.Cost? {
        guard let thread = session.threadID else { return nil }
        return await readOpenCodeStore(lookup) { lookup in
            OpenCodeSessionLookup.export(
                executable: lookup.executable, environment: lookup.environment,
                directory: lookup.workingDirectory, sessionID: thread,
            ).flatMap { ExternalDelegationReceipt.Cost.openCode(export: $0, sessionID: thread, wallSeconds: nil) }
        }
    }
}

/// The cost line in a worker's result message: total, then each token kind, turns, time, class and model.
enum DelegationCostLine {
    static func render(
        usage: TokenUsage, model: String?, turns: Int?, wallSeconds: Int?,
        jev: ExternalDelegationReceipt.JevRecommendation?,
    ) -> String {
        var parts = [
            "Kosten: \(TokenUsage.format(usage.total)) Tokens",
            "neu \(TokenUsage.format(usage.input))",
            "Cache-Read \(TokenUsage.format(usage.cachedInput))",
            "Cache-Write \(TokenUsage.format(usage.cacheWrite))",
            "Ausgabe \(TokenUsage.format(usage.output))",
        ]
        if let turns {
            parts.append("\(turns) Züge")
        }
        if let wallSeconds {
            parts.append("\(max(1, (wallSeconds + 30) / 60)) min")
        }
        if let taskClass = jev?.taskClass {
            parts.append("Klasse \(taskClass)" + (jev?.taskClassSource.map { " (\($0))" } ?? ""))
        }
        if let model {
            parts.append("Modell \(model)")
        }
        return parts.joined(separator: " · ")
    }
}

/// TC#135: the intakes text decisions left `planned` are settled at the first report or lead decision after the
/// state is loaded, and again at the next ones while a decided intake could not move (a binding update in flight,
/// a lead task not yet on its new thread, a failed save), at most `maximumPasses` passes in a row: an intake that
/// can never move (its lead was replaced) must not make every later report read all receipts again. A live settle
/// that did not apply starts the passes afresh, also while a pass runs.
@MainActor
enum DelegationIntakeReconciliation {
    static let maximumPasses = 3
    static var isSettled = false
    static var isRunning = false
    static var passes = 0
    static var generation = 0

    static func retry() {
        generation += 1
        (isSettled, passes) = (false, 0)
    }

    /// Passes until no retry arrived during the last; nil when none ran (settled, running or not loaded).
    static func run(
        controller: OrchestrationController, inbox: DelegationInbox,
    ) async -> (settled: Int, pending: Int)? {
        guard !isSettled, !isRunning else { return nil }
        isRunning = true
        defer { isRunning = false }
        var result: (settled: Int, pending: Int)?
        var start: Int
        repeat {
            start = generation
            guard let pass = await CockpitRootView.reconcileDelegationIntakes(controller: controller, inbox: inbox)
            else { return result }
            passes += 1
            result = ((result?.settled ?? 0) + pass.settled, pass.pending)
        } while generation != start
        isSettled = result?.pending == 0 || passes >= maximumPasses
        return result
    }
}

extension CockpitRootView {
    /// Settles every stale intake of an already decided delegation: how many moved and how many decided ones
    /// could not move; nil before the state is loaded.
    static func reconcileDelegationIntakes(
        controller: OrchestrationController, inbox: DelegationInbox,
    ) async -> (settled: Int, pending: Int)? {
        guard let ids = controller.plannedDelegationIntakes else { return nil }
        let receipts = await Task.detached(priority: .utility) {
            ids.compactMap { inbox.externalReceipt(id: $0) }
        }.value
        var result = (settled: 0, pending: 0)
        for receipt in receipts where DelegationIntakeSettlement.of(receipt) != nil {
            if await settleDelegationIntake(receipt, controller: controller) {
                result.settled += 1
            } else {
                result.pending += 1
            }
        }
        return result
    }

    func reconcileDecidedDelegationIntakes() async {
        guard let controller = orchestration,
              let result = await DelegationIntakeReconciliation.run(controller: controller, inbox: .standard)
        else { return }
        CockpitOrchestrationLog.logger.notice("""
        stale plan intakes settled: \(result.settled, privacy: .public), pending: \(result.pending, privacy: .public)
        """)
    }
}
