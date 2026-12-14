import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

extension CockpitRootView {
    /// Independent of delegation/model work: stopping must not queue behind a long agent turn.
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runSessionStopControlCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        let inbox = SessionStopInbox(inbox: .standard)
        do {
            // Listed off the main thread; an unchanged inbox is not listed again (`InboxListingCache`).
            let receipts = try await Task.detached(priority: .utility) { try inbox.receipts() }.value
            for receipt in receipts {
                if receipt.phase == .stopping {
                    _ = try inbox.transition(
                        id: receipt.request.id, expected: .stopping, to: .unknown, stopped: 0, failed: 1,
                        detail: "App restarted during stop; no automatic replay.",
                    )
                } else if receipt.phase == .queued {
                    CockpitLoopSlotWatchdog.step("executeSessionStop \(receipt.request.id)")
                    await executeSessionStop(receipt.request, inbox: inbox)
                }
            }
            return receipts.contains { [.queued, .stopping].contains($0.phase) }
        } catch {
            CockpitOrchestrationLog.logger.error("session-stop receipt read/write failed")
            return true
        }
    }

    func executeSessionStop(_ request: SessionStopRequest, inbox: SessionStopInbox) async {
        do {
            let session = try sessionStopTarget(request)
            let lead = try await authorizeSessionStop(request, target: session)
            // Authorization reads can suspend. Recheck the exact account/thread before effects.
            let currentTarget = try sessionStopTarget(request)
            guard currentTarget.path == session.path, currentTarget.projectID == session.projectID else {
                throw SessionStopControlError.targetChanged
            }
            // A running delivery is not stopped out from under itself (SPAR-AC-9); another tile's
            // delivery does not refuse this stop (#159).
            if let reason = runningDeliveryReason(of: session.id, sessionPath: session.path) {
                CockpitOrchestrationLog.logger.notice("session stop refused: \(reason, privacy: .public)")
                throw SessionStopControlError.deliveryRunning
            }
            _ = try inbox.transition(id: request.id, expected: .queued, to: .stopping, stopped: 0, failed: 0)
            guard var report = await executeScopeStop(.session(session.id, includesWorkers: false), origin: .control)
            else {
                throw SessionStopControlError.busy
            }
            // A frontend whose children still spawn work while it stops (a waiting shell loop) left
            // one first stop incomplete although a second one at once succeeded (vsmBooking,
            // 13.10.2026). One bounded repeat through the same checks; never a loop.
            if !report.failures.isEmpty, (try? sessionStopTarget(request))?.path == session.path {
                try? await Task.sleep(for: .seconds(2))
                // A restart the user started meanwhile released the restart lock; it stays running.
                if CockpitScopeStopLatch.shared.state.sessions.contains(session.id),
                   (try? sessionStopTarget(request))?.path == session.path,
                   let repeated = await executeScopeStop(
                       .session(session.id, includesWorkers: false),
                       origin: .control,
                   ) {
                    report = repeated
                }
            }
            try await finishSessionStop(
                request, original: session, lead: lead, failures: report.failures, inbox: inbox,
            )
        } catch {
            // If effects may have begun, report uncertainty rather than replaying the intent.
            guard let current = try? inbox.status(id: request.id),
                  current.phase == .queued || current.phase == .stopping else { return }
            _ = try? inbox.transition(
                id: request.id, expected: current.phase, to: current.phase == .queued ? .failed : .unknown,
                stopped: 0, failed: 1,
                detail: (error as? SessionStopControlError)?.rawValue ?? (error as? CockpitControlRefusal)?
                    .errorDescription ?? String(reflecting: type(of: error)),
            )
        }
    }

    private func finishSessionStop(
        _ request: SessionStopRequest, original: WorkspaceSession, lead: SessionID?,
        failures: [CockpitGlobalStopFailure], inbox: SessionStopInbox,
    ) async throws {
        let latch = CockpitScopeStopLatch.shared
        guard failures.isEmpty, !latch.loadFailed, latch.state.sessions.contains(original.id),
              latch.persistenceErrorType == nil else {
            _ = try inbox.transition(
                id: request.id, expected: .stopping, to: .failed, stopped: 0, failed: max(1, failures.count),
                detail: "Stop incomplete; restart lock remains. Inspect the target before another request.",
                failureDiagnostics: failures.map(SessionStopFailureDiagnostic.init),
            )
            return
        }
        // The stop is confirmed: its lead's unreported worker gets its one end report. Both reads
        // suspend, so target and restart lock are read again before the close: a tile the user
        // started meanwhile is not closed.
        let ended = await settleStoppedWorker(original, stoppedBy: lead)
        let closes = request.closesTile == true && lead != nil
        if closes, !ended, try keepsTileWithoutEndReport(request, worker: original.id, inbox: inbox) {
            return
        }
        let completion = closes ? await stoppedWorkerCompletion(original) : nil
        let current = try sessionStopTarget(request)
        guard current.path == original.path, current.projectID == original.projectID else {
            throw SessionStopControlError.targetChanged
        }
        guard latch.state.sessions.contains(original.id) else { throw SessionStopControlError.restarted }
        if request.closesTile == true {
            try await closeStoppedTile(current, record: completion, latch: latch)
            let closed = try sessionStopTarget(request)
            guard closed.path == original.path, closed.projectID == original.projectID,
                  !workspaceTiles.isVisible(closed.id),
                  runtimeStore.runtime(for: closed.id)?.lifecycle.isRunning != true else {
                throw SessionStopControlError.targetChanged
            }
        }
        _ = try inbox.transition(
            id: request.id, expected: .stopping, to: request.closesTile == true ? .closed : .stopped,
            stopped: 1, failed: 0,
            detail: (request.closesTile == true
                ? "Original session stopped and tile closed; history and Goal retained."
                : "Session stopped and restart locked; tile, history and Goal retained.")
                + (ended ? CockpitStoppedWorkerReceipt.stopDetail : ""),
        )
    }

    /// The end report is the record of an unreported worker: without it its tile stays open (TC#55).
    private func keepsTileWithoutEndReport(
        _ request: SessionStopRequest, worker: SessionID, inbox: SessionStopInbox,
    ) throws -> Bool {
        let links = CockpitWorkerLinks.shared.links
        guard Self.lacksEndReport(worker, links: links) || Self.lacksUnlinkedEndReport(worker, links: links)
        else { return false }
        _ = try inbox.transition(
            id: request.id, expected: .stopping, to: .failed, stopped: 1, failed: 1,
            detail: SessionStopControlError.endReportMissing.rawValue,
        )
        return true
    }

    private func sessionStopTarget(_ request: SessionStopRequest) throws -> WorkspaceSession {
        guard let uuid = UUID(uuidString: request.sessionID),
              let session = revivedSession(where: { $0.id.rawValue == uuid }) else {
            throw SessionStopControlError.targetChanged
        }
        // An external operator addresses the tile: its account or thread may have changed since the
        // request was written (runtime switch, account move), and the tile is what the person sees.
        // A managed agent stays bound to the exact account/thread it named (28.10.2026).
        guard request.caller != nil else { return session }
        guard session.accountID.rawValue.uuidString.lowercased() == request.accountID,
              Self.normalizedThreadID(session.threadID) == request.expectedThreadID else {
            throw SessionStopControlError.targetChanged
        }
        return session
    }

    /// The verified managed caller; nil for the operator (an admitted external request or the app),
    /// who answers to nobody's link. The gate decides first (`CockpitControlGate`).
    private func authorizeSessionStop(
        _ request: SessionStopRequest, target: WorkspaceSession,
    ) async throws -> SessionID? {
        let admitted = try CockpitControlGate.admit(request)
        // The operator addresses any tile; a tile acts only through its own verified caller binding.
        guard let hints = request.caller else {
            guard admitted.tile == nil else { throw SessionStopControlError.unauthorized }
            return nil
        }
        let entries = sessionInsightEntries()
        let caller = await Task.detached(priority: .utility) {
            SessionInsightCaller.resolve(hints, in: entries)
        }.value
        guard let caller, caller.mayWrite, let account = hints.accountID,
              caller.entry.accountID?.lowercased() == account.lowercased(),
              caller.entry.nativeThreadID == request.sourceThreadID,
              caller.entry.workingDirectory == hints.workingDirectory,
              let sourceID = UUID(uuidString: caller.entry.id) else { throw SessionStopControlError.unauthorized }
        let source = SessionID(rawValue: sourceID)
        // The caller the hints name is the tile the helper bound by its capability, never another (F7).
        guard admitted.tile == nil || admitted.tile == source,
              let currentSource = workspaceSessions.first(where: { $0.id == source }),
              currentSource.accountID.rawValue.uuidString.lowercased() == account.lowercased(),
              currentSource.threadID == request.sourceThreadID,
              currentSource.path == hints.workingDirectory else { throw SessionStopControlError.unauthorized }
        // Managed agents may stop themselves, their own linked workers and, as a project's bound lead, any
        // worker of that project another source started (#146); never sibling sessions.
        let owned = CockpitStopScope.session(source, includesWorkers: true).sessions(
            open: [], links: CockpitWorkerLinks.shared.links,
        )
        var projectLead = projectLeadOfProjectWorker(target), reportedReceipt = false
        if projectLead == nil, !owned.contains(target.id), let lead = await projectLeadOfReportedWorker(target) {
            (projectLead, reportedReceipt) = (lead, true)
        }
        guard owned.contains(target.id) || projectLead == source else {
            throw SessionStopControlError.unauthorized
        }
        // The caller owns the target here, so a refused close is no foreign sender: leads read
        // SOURCE_UNAUTHORIZED as a lost worker link (vsmBooking 46FA28DA, 9.11.2026).
        guard request.closesTile == true else { return source }
        guard await mayCloseSessionStopTarget(
            target, source: source, projectLead: projectLead, reportedReceipt: reportedReceipt,
        ) else { throw SessionStopControlError.closeRefused }
        return source
    }

    /// Recording its completion suspends before the frontend stops: the restart lock is read again right
    /// before it, and a target restarted meanwhile keeps running (TC#55).
    func closeStoppedTile(
        _ tile: WorkspaceSession, record: WorkerCompletionRecord?, latch: CockpitScopeStopLatch = .shared,
    ) async throws {
        // An unreadable lock proves no rest either: the target is not closed.
        let locked = { !latch.loadFailed && latch.state.sessions.contains(tile.id) }
        do {
            try await closeSessionTile(
                tile, reason: "Über cockpit_session_stop geschlossen", sessionRecord: record, stillAllowed: locked,
            )
        } catch is CancellationError where !locked() {
            throw SessionStopControlError.restarted
        }
    }

    /// A linked worker without report, original or the stop's end report, in the delegation inbox.
    static func lacksEndReport(
        _ worker: SessionID, links: [SessionID: WorkerLink], inbox: DelegationInbox = .standard,
    ) -> Bool {
        guard let link = links[worker], !link.reported else { return false }
        return !CockpitDelegationTerminalOutcome.hasOriginalReport(link.delegationID, in: inbox)
    }

    /// A lead closes its own worker once that reported, so its completion is recorded, or once it rests
    /// stopped: then the stop's end report is that record (`CockpitStoppedWorkerReceipt`). Itself never.
    /// Before 27.10.2026 `close_tile` was the external operator's only, and the bmos lead had to ask the
    /// user to close its finished worker 75BD4AA1 after stopping it. Without `stopped` only the report counts.
    static func mayCloseOwnWorker(
        _ target: SessionID, source: SessionID, links: [SessionID: WorkerLink], stopped: Bool = false,
    ) -> Bool {
        guard target != source, let link = links[target], link.reported || stopped else { return false }
        return CockpitStopScope.session(source, includesWorkers: true).sessions(open: [], links: links)
            .contains(target)
    }
}

enum SessionStopControlError: String, Error {
    case targetChanged = "TARGET_CHANGED: session/account/thread no longer match."
    case unauthorized = """
    SOURCE_UNAUTHORIZED: only self or own linked workers may be stopped, reported or stopped ones closed.
    """
    case closeRefused = """
    CLOSE_REFUSED: nothing was stopped. close_tile is only for an own worker, or as the project's bound \
    lead a worker of its project, that reported or is already stopped, never for yourself. To stop the \
    target, send a new request (new request_id) without close_tile; close_tile may follow once it is stopped.
    """
    case endReportMissing = """
    END_REPORT_MISSING: stopped, but its end report could not be written; the tile stays open. \
    Inspect the delegation inbox, then close_tile again.
    """
    case restarted = "TARGET_RESTARTED: the target was started again during the stop; nothing was closed."
    case busy = "STOP_BUSY: outcome not confirmed; inspect the target."
    case deliveryRunning = "DELIVERY_RUNNING: a release is running; stop refuses instead of cutting it off."
}

private extension SessionStopFailureDiagnostic {
    init(_ failure: CockpitGlobalStopFailure) {
        let action = failure.actionID
        self.init(
            stage: .init(rawValue: failure.stage.rawValue) ?? .action,
            actionKind: action.flatMap { .init(rawValue: $0.kind.rawValue) },
            actionBindingSHA256: action.map { Self.sha256($0.binding) },
            errorType: Self.sanitizedErrorType(failure.errorType),
        )
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitizedErrorType(_ value: String) -> String {
        let allowed = value.unicodeScalars.allSatisfy {
            $0.value == 46 || $0.value == 95 || $0.value == 36
                || (48 ... 57).contains($0.value) || (65 ... 90).contains($0.value)
                || (97 ... 122).contains($0.value)
        }
        return allowed && value.utf8.count <= 160 ? value : "SanitizedErrorType"
    }
}
