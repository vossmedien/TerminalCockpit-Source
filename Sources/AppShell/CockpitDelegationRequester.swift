import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// Which session a `cockpit_delegate` request without a session binding came from. Codex runs its tools
/// in the account's shared app-server, so only the folder can tell sessions of one account apart; a
/// request whose folder no running session has is no session's. Guessing "any active session of the
/// account" sent the refusal of d329c5f9 (vsmBooking, 06.10.) into a BetterIPTV session, and its
/// requester waited six days for a worker that never started.
enum CockpitDelegationRequester {
    struct Candidate: Equatable {
        let id: SessionID
        let accountID: String
        let path: String
        let active: Bool
    }

    static func byAccountAndFolder(
        _ running: [Candidate], accountID: String?, workingDirectory: String,
    ) -> SessionID? {
        let inFolder = running.filter {
            $0.accountID.caseInsensitiveCompare(accountID ?? "") == .orderedSame
                && $0.path == workingDirectory
        }
        return (inFolder.first(where: \.active) ?? inFolder.first)?.id
    }
}

extension CockpitRootView {
    func requester(of request: DelegationRequest) -> WorkspaceSession? {
        // An agent outside the Cockpit declared itself; no session is guessed for it.
        guard request.externalAgentID == nil else { return nil }
        // A request that names its session is that session's or no one's: guessing by account and
        // folder once started a worker in the wrong repository.
        if let named = request.sessionID {
            let id = UUID(uuidString: named)
            return workspaceSessions.first { $0.id.rawValue == id }
        }
        let ancestors = Set(request.processAncestors)
        let running = workspaceSessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
        if let session = running.first(where: { session in
            runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier.map(ancestors.contains) == true
        }) {
            return session
        }
        // Codex runs its tools in the account's shared app-server: match account and folder,
        // preferring a session with a running turn, since the request came from one; never another folder.
        let candidates = running.map {
            CockpitDelegationRequester.Candidate(
                id: $0.id, accountID: $0.accountID.rawValue.uuidString, path: $0.path,
                active: orchestration?.nativeThreadStatuses[$0.id] == "active",
            )
        }
        let id = CockpitDelegationRequester.byAccountAndFolder(
            candidates, accountID: request.accountID, workingDirectory: request.workingDirectory,
        )
        return running.first { $0.id == id }
    }

    /// A stopped requester or project starts no worker and the request is not replayed after
    /// "Fortsetzen"; an old request or one declined before would only bring an outdated refusal.
    /// Either way its receipt says it never started.
    func dropsDelegation(_ request: DelegationRequest, requester: WorkspaceSession) -> Bool {
        let reason: String
        if CockpitScopeStopLatch.shared.blocks(session: requester.id, project: requester.projectID) {
            CockpitOrchestrationLog.logger.notice("delegation \(request.id, privacy: .public) dropped: scope stopped")
            reason = String(localized: "Arbeit ist gestoppt.", bundle: .main)
        } else if CockpitDelegationFailures.isStale(request) {
            CockpitOrchestrationLog.logger.notice("delegation \(request.id, privacy: .public) dropped as stale")
            reason = CockpitDelegationFailures.reasons[request.id]
                ?? String(localized: "Der Auftrag ist veraltet.", bundle: .main)
        } else {
            return false
        }
        settleDelegationReceipt(request.id, state: .declined, reason: reason)
        return true
    }

    /// A request that names no session and matches none is declined in its own receipt and in the
    /// coordinator's chat: there is no session to tell, and silence left it "unknown" for good.
    func declineUnattributedDelegation(_ request: DelegationRequest) async {
        let reason = String(
            localized: """
            Nicht gestartet: Die anfragende Session ist nicht erkennbar oder nicht mehr vorhanden (keine \
            Cockpit-Sessionbindung und keine laufende Session dieses Kontos im Ordner \(request.workingDirectory)).
            """,
            bundle: .main,
        )
        CockpitOrchestrationLog.logger.error("delegation \(request.id, privacy: .public) without session")
        settleDelegationReceipt(request.id, state: .declined, reason: reason)
        await orchestration?.noteInChat(
            String(localized: "Delegation \(request.id) nicht gestartet. \(reason)", bundle: .main),
        )
    }

    /// Records a session delegation's outcome in its receipt, off the main thread.
    func settleDelegationReceipt(
        _ id: String, state: ExternalDelegationReceipt.State, reason: String? = nil, worker: SessionID? = nil,
    ) {
        let inbox = DelegationInbox.standard
        let workerID = worker?.rawValue.uuidString
        if state == .started {
            CockpitDelegationFailureNotices.withdraw(id)
        }
        let reason = state == .started
            ? reason ?? CockpitAutomaticAccountSelection.substitutions.removeValue(forKey: id) : reason
        Task {
            let (endedUnstarted, lostStart) = await Task.detached(priority: .utility) {
                let unstarted = inbox.sessionReceipt(id: id).map { [.received, .approved].contains($0.state) }
                let settled = inbox.settleSessionReceipt(
                    id: id, state: state, reason: reason, workerSessionID: workerID,
                )
                // #348: a start that lost against its withdrawal or a `continues` successor opened a tile that
                // must not work: its receipt stays ended.
                let ended = inbox.sessionReceipt(id: id).map { $0.withdrawnAt != nil || $0.isSuperseded } == true
                return (settled && state == .declined && unstarted == true, !settled && state == .started && ended)
            }.value
            if lostStart, let worker {
                CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) ended before its start")
                _ = await executeScopeStop(.session(worker, includesWorkers: false), origin: .control)
            }
            if endedUnstarted {
                await orchestration?.cancelDelegationIntake(
                    delegationID: id, reason: reason ?? DelegationDependencyError.invalid.localizedDescription,
                )
            }
        }
    }
}

extension CockpitInventory {
    /// A `cockpit_delegate` receipt as the coordinator sees it; the goal text stays in the receipt.
    /// A stalled delegation stays visible however many newer ones passed it: they get their own limit,
    /// ahead of the newest of the others.
    nonisolated static func delegationObservations(
        _ receipts: [ExternalDelegationReceipt], limit: Int, launchHold: LaunchHoldState? = nil,
    ) -> [DelegationObservation] {
        let stalled = receipts.filter { $0.stallReason(launchHold: launchHold) != nil }
        let moving = receipts.filter { $0.stallReason(launchHold: launchHold) == nil }
        return (stalled.prefix(limit) + moving.prefix(limit)).map { DelegationObservation($0, launchHold: launchHold) }
    }

    struct DelegationObservation: Encodable, Sendable {
        let delegationID: String
        let state: String
        let reason: String?
        /// Why it does not move on its own (a dependency, a queue, a worker silent at rest); nil while it does.
        let stalled: String?
        let dependsOn: [String]?
        let externalAgentID: String?
        let workerSessionID: String?
        let updatedAt: Date

        nonisolated init(_ receipt: ExternalDelegationReceipt, launchHold: LaunchHoldState? = nil) {
            delegationID = receipt.id
            state = receipt.state.rawValue
            reason = receipt.reason.map { String($0.prefix(300)) }
            stalled = receipt.stallReason(launchHold: launchHold).map { String($0.prefix(300)) }
            dependsOn = receipt.dependsOn
            externalAgentID = receipt.externalAgentID.isEmpty ? nil : receipt.externalAgentID
            workerSessionID = receipt.sessionID
            updatedAt = receipt.updatedAt
        }
    }
}
