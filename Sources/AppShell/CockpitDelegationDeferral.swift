import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// A delegation whose plan failed only because the coordinator was busy, timed out or not
/// reachable stays queued instead of being declined: it is planned again in the first delegation
/// cycle with a free coordinator, under its own ID and with its planning file kept for a restart.
/// After a restart one such plan waited 600 s and was then declined for good (e1788d5b, 13.10.).
/// Pending prerequisites keep the same request without an age-based cancellation.
@MainActor
enum CockpitDelegationDeferrals {
    static var waiting: [String: DelegationRequest] = [:]
    /// Taken for this cycle's plan but not yet planned: a STOP still reaches them (`discarded`).
    static var claimed: [String: DelegationRequest] = [:]
    /// One plan per request at a time: a recovery pass must not claim the same intent twice and
    /// produce two different session IDs for one handoff.
    static var inFlight = Set<String>()
    static var discarded = Set<String>()
    /// IDs whose requester already heard that its request waits; it hears it once.
    static var told = Set<String>()
    static var waitingReasons: [String: String] = [:]
    /// Last overlap wait reason commented on the bound board ticket per delegation (once per wait start).
    static var overlapCommented: [String: String] = [:]
    /// How long one plan waits for another coordinator call before it goes back to the queue.
    static let busyWait: Duration = .seconds(120)
    /// How long one coordinator plan may take; a usual plan takes 15 to 40 s.
    static let turnLimit: Duration = .seconds(180)

    /// `OrchestrationError.unavailable` tells a chat user to send again; a request here comes back by itself.
    static let coordinatorAway = "Der Orchestrator ist gerade nicht erreichbar; der Auftrag wird automatisch "
        + "erneut geplant. Nicht neu senden."

    /// What holds a request back; only a new reason reaches its receipt and the log, once. A note the
    /// report writer lock kept busy is not remembered, so a later pass notes it instead of never (#363).
    static func noteWaiting(_ id: String, reason: String, in inbox: DelegationInbox = .standard) {
        guard waitingReasons[id] != reason, inbox.noteWaiting(id: id, reason: reason) else { return }
        waitingReasons[id] = reason
        CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) waits: \(reason, privacy: .public)")
    }

    /// Posts the overlap wait reason once per wait start on the delegation's bound ticket.
    @discardableResult
    static func postOverlapCommentIfNeeded(
        delegationID: String,
        reason: String,
        ticket: BoardIssueReference?,
        board: (any BoardPort)?,
    ) async -> Bool {
        guard let ticket, let board, overlapCommented[delegationID] != reason else { return false }
        overlapCommented[delegationID] = reason
        do {
            try await board.comment(on: ticket, text: reason)
            return true
        } catch {
            CockpitOrchestrationLog.logger.error(
                "delegation \(delegationID, privacy: .public) overlap comment failed: \(error, privacy: .public)",
            )
            return false
        }
    }

    static func clearWaitingState(_ id: String) {
        waiting[id] = nil
        claimed[id] = nil
        waitingReasons[id] = nil
        overlapCommented[id] = nil
        resolveDeviceConflictInInbox(delegationID: id)
    }

    /// A capacity bottleneck or a missing measurement ends no request: it waits for the next cycle
    /// instead of failing the start (K1). `CockpitWorkerCapacityBound` is the measured bound of the
    /// saving mode; `CockpitWorkerCapacityFailure` is the existing one.
    static func isRetryable(_ error: any Error) -> Bool {
        if let dependency = error as? DelegationDependencyError, dependency.isWaiting {
            return true
        }
        // Not yet read OpenCode login state: the next pass knows it (review 3.11.2026).
        if error is CockpitWorkerCapacityFailure || error is CockpitWorkerCapacityBound
            || error is OpenCodeWorkTargets.NotLoaded || error is ProjectLeadSwitchPending {
            return true
        }
        let failure = error as? OrchestrationError
        return failure == .unavailable || failure == .evaluationTimedOut
    }

    static func mayPlan(_ receipt: ExternalDelegationReceipt?) -> Bool {
        receipt.map { $0.state == .received && $0.reason == nil } ?? true
    }

    nonisolated static func mayLaunch(_ receipt: ExternalDelegationReceipt?) -> Bool {
        receipt.map { $0.state == .approved && $0.reason == nil } ?? true
    }

    nonisolated static func requireActiveHandoff(
        _ intentID: String, in inbox: DelegationInbox = .standard, permitsStarted: Bool = false,
    ) throws {
        guard intentID.hasPrefix(OrchestratorAction.handoffPrefix) else { return }
        // A lead that passed the prefixed intent as handoff_id produced it twice; the receipt has none.
        let id = OrchestratorAction.normalizedHandoffID(intentID) ?? ""
        let receipt = inbox.externalReceipt(id: id)
        let readable = receipt != nil || inbox.isExternalReceiptMissing(id: id)
        // `ended` only says the session was gone: a worker that came back still gets its brief. A started
        // receipt's `reason` is only a note, such as the account it started on instead of the exhausted one
        // asked for; every end changes the state. Read as an end, it rejected nine such briefs (TC#153).
        let running = receipt?.state == .started || receipt?.state == .ended
        guard readable, mayLaunch(receipt) || (permitsStarted && running)
        else { throw NativeControlError("Die Delegation ist nicht mehr zum Start oder Versand freigegeben.") }
    }

    /// The persisted approval outcome is binding; a rejected transition starts nothing.
    static func startAfterApproval(
        _ approved: Bool, start: () async throws -> SessionID,
    ) async rethrows -> SessionID? {
        guard approved else { return nil }
        return try await start()
    }

    /// Removes only requests with an explicit terminal failure, never merely old waiting requests.
    static func takeFailed() -> [DelegationRequest] {
        let failed = waiting.values.filter { CockpitDelegationFailures.isStale($0) }
        for request in failed {
            waiting[request.id] = nil
            waitingReasons[request.id] = nil
            overlapCommented[request.id] = nil
            resolveDeviceConflictInInbox(delegationID: request.id)
        }
        return failed.sorted { $0.createdAt < $1.createdAt }
    }

    /// Independent lead requests need no coordinator slot; the rest wait until it is free.
    static func take(
        coordinatorFree: Bool,
        independentlyAllowed: (DelegationRequest) -> Bool = { _ in false },
        prerequisitesChanged: (DelegationRequest) -> Bool = { _ in true },
    ) -> [DelegationRequest] {
        let due = waiting.values.filter {
            (coordinatorFree || independentlyAllowed($0)) && prerequisitesChanged($0)
        }
        .sorted { $0.createdAt < $1.createdAt }
        due.forEach { waiting[$0.id] = nil; claimed[$0.id] = $0 }
        return due
    }
}

extension CockpitRootView {
    /// Final receipts never return to the queue. Missing legacy receipts keep their old path.
    func delegationStillNeedsPlanning(_ id: String, in inbox: DelegationInbox = .standard) -> Bool {
        let receipt = inbox.externalReceipt(id: id)
        let readable = receipt != nil || inbox.isExternalReceiptMissing(id: id)
        guard !readable || !CockpitDelegationDeferrals.mayPlan(receipt) else { return true }
        CockpitDelegationDeferrals.clearWaitingState(id)
        resolveDeviceConflictInInbox(for: id)
        CockpitWorkerPlans.chosen[id] = nil
        _ = CockpitWorkerLinks.shared.takeApproval(id)
        inbox.finishPlanning(id)
        return false
    }

    /// Keeps the same request until its prerequisite changes or explicit authorization ends.
    func deferDelegation(
        _ request: DelegationRequest, requester: SessionID?, reason: String? = nil,
        error: (any Error)? = nil, in inbox: DelegationInbox = .standard,
    ) -> Bool {
        guard delegationStillNeedsPlanning(request.id, in: inbox),
              !CockpitDelegationFailures.isStale(request), !CockpitGlobalStopPolicy.shared.isStopped,
              !CockpitScopeStopLatch.shared.blocks(session: requester) else { return false }
        let isOverlapWait = (error as? DelegationDependencyError)?.isOverlap == true
        if request.hasDependencyPlan || isOverlapWait {
            do { try inbox.retainDependencyPlanning(request) }
            catch { return false }
        }
        CockpitDelegationDeferrals.waiting[request.id] = request
        CockpitWorkerPlans.chosen[request.id] = nil
        let unavailable = OrchestrationError.unavailable.localizedDescription
        let detail = reason.flatMap { $0 == unavailable ? nil : $0 } ?? CockpitDelegationDeferrals.coordinatorAway
        CockpitDelegationDeferrals.noteWaiting(request.id, reason: detail, in: inbox)
        if isOverlapWait {
            postOverlapWaitComment(for: request.id, reason: detail)
        }
        if let devices = (error as? DelegationDependencyError)?.busyDevices, !devices.isEmpty {
            recordDeviceConflictInInbox(for: request.id, devices: devices, reason: detail, requester: requester)
        } else {
            resolveDeviceConflictInInbox(for: request.id)
        }
        if let requester, CockpitDelegationDeferrals.told.insert(request.id).inserted {
            CockpitWorkerLinks.shared.queue(
                isProjectLeadRequest(request) || isOverlapWait ? String(
                    localized: """
                    [Cockpit] Delegation \(request.id) wartet: \(detail) Derselbe Auftrag \
                    wird automatisch erneut geprüft; reiche ihn nicht erneut ein.
                    """,
                    bundle: .main,
                ) : String(
                    localized: """
                    [Cockpit] Die Delegation \(request.id) wartet, weil der Orchestrator gerade beschäftigt oder \
                    nicht erreichbar ist; sie wird automatisch erneut geplant. Reiche sie nicht erneut ein.
                    """,
                    bundle: .main,
                ),
                for: requester, sender: .cockpit,
            )
        }
        return true
    }

    func postOverlapWaitComment(for id: String, reason: String) {
        guard let ticket = CockpitBoardLeadBindings.shared.book.ticket(of: id),
              let board = CockpitBoardComposition.shared.connectedAdapter,
              CockpitDelegationDeferrals.overlapCommented[id] != reason else { return }
        Task {
            _ = await CockpitDelegationDeferrals.postOverlapCommentIfNeeded(
                delegationID: id, reason: reason, ticket: ticket, board: board,
            )
        }
    }

    /// A STOP ends waiting delegations of its scope (all of them for the global one): a request
    /// deferred before the STOP must not start its worker after the user lifts it.
    func discardDeferredDelegations(sessions: Set<SessionID>?, project: ProjectID?) {
        let deferrals = CockpitDelegationDeferrals.self
        let stopped = (Array(deferrals.waiting.values) + Array(deferrals.claimed.values)).filter { request in
            guard let sessions else { return true }
            let requester = requester(of: request)
            return requester.map { sessions.contains($0.id) || $0.projectID == project } ?? false
        }
        let inbox = DelegationInbox.standard
        let reason = String(localized: "Durch einen Stopp verworfen; nichts gestartet.", bundle: .main)
        for request in stopped {
            CockpitDelegationDeferrals.waiting[request.id] = nil
            CockpitDelegationDeferrals.waitingReasons[request.id] = nil
            CockpitDelegationDeferrals.overlapCommented[request.id] = nil
            resolveDeviceConflictInInbox(for: request.id)
            CockpitWorkerPlans.chosen[request.id] = nil
            if CockpitDelegationDeferrals.claimed.removeValue(forKey: request.id) != nil {
                CockpitDelegationDeferrals.discarded.insert(request.id)
            }
            settleDelegationReceipt(request.id, state: .declined, reason: reason)
            Task.detached(priority: .utility) { inbox.finishPlanning(request.id) }
        }
    }

    /// The coordinator's plan and its worker start, timed for the log; nil when the request was
    /// declined, or waits because the coordinator was busy, timed out or not reachable.
    func coordinatorPlan(
        _ request: DelegationRequest, requester: WorkspaceSession, title: String,
    ) async -> (OrchestrationSessionRequestResult, OrchestratorAction)? {
        let clock = ContinuousClock(), began = clock.now
        let result: OrchestrationSessionRequestResult
        do {
            result = try await planManagedDelegation(request, requester: requester, title: title)
        } catch {
            guard delegationStillNeedsPlanning(request.id) else { return nil }
            guard !CockpitDelegationDeferrals.isRetryable(error) || !deferDelegation(
                request, requester: requester.id, reason: error.localizedDescription, error: error,
            )
            else { return nil }
            declineDelegation(request.id, requester: requester.id, reason: error.localizedDescription)
            return nil
        }
        guard delegationStillNeedsPlanning(request.id) else { return nil }
        let seconds = (clock.now - began).components.seconds
        CockpitOrchestrationLog.logger.notice("delegation \(request.id, privacy: .public) planned in \(seconds)s")
        guard let action = Self.plannedDelegationAction(result) else {
            guard !result.retryable || !deferDelegation(request, requester: requester.id, reason: result.answer)
            else { return nil }
            declineDelegation(request.id, requester: requester.id, reason: result.answer)
            return nil
        }
        return (result, action)
    }

    /// Retry waiting prerequisites with the same IDs; explicit failures remain terminal.
    func dueDeferredDelegations() async -> [DelegationRequest] {
        let inbox = DelegationInbox.standard
        for request in CockpitDelegationDeferrals.takeFailed() {
            resolveDeviceConflictInInbox(for: request.id)
            let reason = CockpitDelegationFailures.reasons[request.id]
                ?? String(localized: "Der Start wurde ausdrücklich abgelehnt.", bundle: .main)
            if let requester = requester(of: request) {
                declineDelegation(request.id, requester: requester.id, reason: reason)
            } else {
                settleDelegationReceipt(request.id, state: .declined, reason: reason)
            }
            await Task.detached(priority: .utility) { inbox.finishPlanning(request.id) }.value
        }
        let free = orchestration.map { $0.state.settings.enabled && !$0.isPaused && !$0.isEvaluating } == true
        return CockpitDelegationDeferrals.take(
            coordinatorFree: free, independentlyAllowed: isProjectLeadRequest,
            prerequisitesChanged: delegationDependenciesChanged,
        )
    }
}
