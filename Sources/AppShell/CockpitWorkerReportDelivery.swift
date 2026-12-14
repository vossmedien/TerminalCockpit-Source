import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// A report file is retained until its exact body has a confirmed durable recipient. `external`: the
    /// delegation has an external agent's receipt.
    func deliverWorkerReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox, external: Bool) async {
        let report = pending.report
        // The commit below writes into the watched inbox; a held handback must not re-trigger itself.
        if let gate = external ? externalHandbackRetryGate(pending) : leadHandbackRetryGate(pending),
           !LeadHandbackRetries.state.isDue(gate.key, fingerprint: gate.fingerprint, now: .now) {
            return
        }
        // Binds these exact bytes under the writer lock; until then the worker may still replace them.
        // A managed delegation's receipt only mirrors the report; the parent still receives it below.
        do {
            if external {
                // Stays on the main actor: recording settles the external Jev state, which lives there.
                try inbox.commitPendingReport(pending) { recordExternalReport(report) }
            } else {
                try await Self.commitSessionReport(pending, in: inbox)
            }
        } catch { return }
        noteReportedWorkerCommit(report.delegationID, in: inbox)
        // TC#352: in the main checkout the ended delegation's allowlist would refuse the lead's next commit.
        releaseDelegationAllowlist(
            report.delegationID, directory: delegationDirectory(report.delegationID), atReport: true,
        )
        noteReportFollowUps(report, in: inbox) // TC#344: follow-up steps become board tickets
        if external {
            await deliverExternalReport(pending, in: inbox)
            return
        }
        if CockpitWorkerLinks.shared.worker(for: report.delegationID) == nil {
            await deliverGlobalWorkerReport(pending, in: inbox)
            return
        }
        await deliverManagedWorkerReport(pending, in: inbox)
    }

    private func deliverExternalReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async {
        let report = pending.report
        guard let receipt = inbox.agentReceipt(id: report.delegationID) else { return }
        // A stop's abort report the reopened worker's own report replaced stands in for nothing (TC#55, TC#125).
        if CockpitStoppedWorkerReceipt.isSuperseded(report, receipt: receipt) {
            acknowledgeOrLog(pending, in: inbox)
            return
        }
        guard Self.externalReportMatches(report, receipt: receipt) else { return }
        // The requester accepts and integrates itself (TC#64): its receipt is the result, nobody else is
        // asked to review it, and the lead spends no turn on it.
        if receipt.requesterAccepts == true {
            CockpitOrchestrationLog.logger.notice(
                "external delegation \(report.delegationID, privacy: .public) report: acceptance kept by requester",
            )
            acknowledgeOrLog(pending, in: inbox)
            return
        }
        // Only a lead that can receive it; `projectLeadIsReachable` names who cannot.
        guard externalReportProject(receipt).map(projectLeadIsReachable) == true else {
            await handExternalReportToCoordinator(pending, receipt: receipt, in: inbox)
            return
        }
        await ExternalReportLeadNotice.route(
            noticeSent: {
                try await Self.liveExternalReportLeadNotice(ExternalReportLeadNotice.intentID(report.delegationID))
                    || CockpitExternalReportNoticeLedger.shared.delivered(report)
            },
            captureHandback: {
                await captureExternalLeadHandback(pending, reportedAt: receipt.report?.reportedAt, in: inbox)
            },
            // An unreadable package counts as present: its review may still follow.
            handbackPackaged: {
                do { return try inbox.leadHandback(for: report) != nil } catch { return true }
            },
            notify: {
                let outcome = await notifyProjectLeadOfExternalReport(report, receipt: receipt)
                guard [.sent, .alreadySent].contains(outcome) else { return outcome }
                // Without the note the lead could not record its decision: the file stays for the next pass.
                return Self.noteLeadAsked(report.delegationID, in: inbox) ? outcome : .notDelivered("receipt")
            },
            acknowledge: { acknowledgeOrLog(pending, in: inbox) },
        )
    }

    /// The lead got the report as text instead of a handback package: the receipt says so, which opens
    /// the lead's `cockpit_lead_decision` on it (`leadDecidesWithoutRequester`) and tells the requester
    /// who accepts. False when the note could not be saved.
    static func noteLeadAsked(_ delegationID: String, in inbox: DelegationInbox, now: Date = Date()) -> Bool {
        guard var receipt = inbox.agentReceipt(id: delegationID) else { return false }
        guard receipt.leadAskedAt == nil else { return true }
        receipt.leadAskedAt = now
        receipt.updatedAt = now
        return (try? inbox.save(receipt)) != nil
    }

    /// A failed acknowledgement leaves the file for the next pass; it must not vanish without a trace.
    func acknowledgeOrLog(_ pending: PendingDelegationReport, in inbox: DelegationInbox) {
        do { try inbox.acknowledgeReport(pending) }
        catch {
            CockpitInboxStuckReports.logAcknowledgementFailure(pending.id)
        }
    }

    private func deliverManagedWorkerReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async {
        let report = pending.report
        let intentID = "worker-report:" + pending.id
        do {
            // A repeated original report may have a different filename/timestamp after ACK.
            // Reuse its semantic receipt and renew authority; never leave it behind a reported link.
            if var existing = try inbox.leadHandback(for: report) {
                existing = try reboundLeadHandback(existing)
                try await requireLeadHandbackAuthority(existing)
                try inbox.acknowledgeReport(pending)
                CockpitWorkerReportWaits.settle(report.delegationID)
                return
            }
            let journal = NativeInstructionJournal.shared
            // Restart reuses immutable text and follows rebind/handoff copies before falling back to initial.
            if let stored = try await Self.activeReportRecord(for: intentID, in: journal) {
                let handoff = try Self.workerReportHandoff(stored.receipt.authorizationID)
                guard handoff == "worker-handoff:" + report.delegationID else { return }
                let launch = try await journal.lookup(handoff)?.receipt
                _ = try workerReportAuthority(for: stored, launch: launch, logging: false)
                guard try stored.receipt.authorizationID == Self.workerReportAuthorization(
                    pending, handoff: handoff,
                ) else { return }
                await acceptWorkerReport(pending, record: stored, in: inbox)
                return
            }
            // A closed worker tile never proves the claim's authority: its report goes to the lead as a notice.
            guard await !deliverTilelessWorkerReport(pending, in: inbox) else { return }
            try await claimWorkerReport(pending, in: inbox)
        } catch NativeInstructionJournal.Failure.conflictingIntent {
            await quarantineOrHoldConflictingReport(pending, in: inbox)
        } catch {
            if let worker = CockpitWorkerLinks.shared.worker(for: report.delegationID),
               let parent = CockpitWorkerLinks.shared.links[worker]?.parent {
                NativeInputHolds.note(parent, "worker report retained: durable original recipient not confirmed")
                noteWorkerReportWait(pending, reason: "Empfänger nicht dauerhaft bestätigt")
            }
        }
    }

    /// `captured` once the lead handback took the report and its file is acknowledged.
    private func captureExternalLeadHandback(
        _ pending: PendingDelegationReport, reportedAt: Date?, in inbox: DelegationInbox,
    ) async -> ExternalReportLeadNotice.HandbackAttempt {
        let gate = externalHandbackRetryGate(pending)
        do {
            guard let launch = try await NativeInstructionJournal.shared
                .lookup("worker-handoff:" + pending.report.delegationID) else { return .unavailable }
            try await captureLeadHandback(pending, source: launch, in: inbox)
            try inbox.acknowledgeReport(pending)
            if let gate {
                LeadHandbackRetries.state.recordSuccess(gate.key)
            }
            return .captured
        } catch {
            // One line per report and reason; the retry waits per LeadHandbackRetryBackoff.
            let reason = String(String(describing: error).prefix(160))
            let attempt = Self.externalHandbackAttempt(after: error, reportedAt: reportedAt, now: .now)
            if attempt == .unavailable, error is LeadHandbackError {
                // A permanent format mismatch (the file is an external receipt, not a lead handback)
                // never becomes deliverable; keep its bytes out of the retry cycle instead of
                // reporting "invalid" every few minutes (28.10.2026).
                try? inbox.quarantineReport(pending)
            }
            guard let gate, LeadHandbackRetries.state.recordFailure(
                gate.key, reason: reason, fingerprint: gate.fingerprint, now: .now,
            ) else { return attempt }
            if error is LeadHandbackOriginUnavailable {
                // The expected text path of a Claude or OpenCode worker: the lead notice stands in for the
                // package and settles the file, so nothing is retained and nothing failed (TC#61, TC#64).
                CockpitOrchestrationLog.logger.notice(
                    "external report \(pending.id, privacy: .public) goes to the lead as text: no native Goal binding",
                )
                return attempt
            }
            CockpitOrchestrationLog.logger.error(
                "External handback retained \(pending.id, privacy: .public): \(reason, privacy: .public)",
            )
            return attempt
        }
    }

    /// A missing native Goal binding never becomes a package. Every other failure, an unbound context
    /// while a tile reattaches as much as a closed worker tile, is retried; only once it still fails
    /// after `handbackGrace` does the notice stand in, so the lead is never left without the report.
    static func externalHandbackAttempt(
        after error: any Error, reportedAt: Date?, now: Date,
    ) -> ExternalReportLeadNotice.HandbackAttempt {
        if error is LeadHandbackOriginUnavailable {
            return .unavailable
        }
        let elapsed = now.timeIntervalSince(reportedAt ?? .distantPast)
        return elapsed >= ExternalReportLeadNotice.handbackGrace ? .unavailable : .retry
    }

    private func claimWorkerReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async throws {
        let report = pending.report
        let journal = NativeInstructionJournal.shared
        let handoff = "worker-handoff:" + report.delegationID
        guard let worker = CockpitWorkerLinks.shared.worker(for: report.delegationID),
              let link = CockpitWorkerLinks.shared.links[worker], owesClaim(pending, link, inbox),
              await leadTakesWorkerReport(pending, parent: link.parent) else { return }
        // Every check reads the stored launch again: the projection may have evicted an old one meanwhile.
        let authority = try await durableWorkerReportAuthority(handoff: handoff).authority
        var message = await workerReportMessage(report, worker: worker, link: link)
        guard try await durableWorkerReportAuthority(handoff: handoff).authority == authority,
              let parent = workspaceSessions.first(where: { $0.id == link.parent }) else {
            throw SessionInputNotWanted()
        }
        let authorization = try Self.workerReportAuthorization(pending, handoff: handoff)
        var initial = try await makeNativeInstructionReceipt(
            intentID: "worker-report:" + pending.id,
            payloadIdentity: Self.workerReportPayloadIdentity(
                intentID: "worker-report:" + pending.id, authorization: authorization, authority: authority,
            ), text: message, into: parent, authorizationID: authorization, authorizationScope: "worker-report",
        )
        (initial, message) = try await freshWorkerReportBrief(
            initial, text: message, report: report, authority: authority, parent: parent, authorization: authorization,
        )
        initial.workerReportAuthority = try authority.identity()
        guard try await durableWorkerReportAuthority(handoff: handoff).authority == authority else {
            throw SessionInputNotWanted()
        }
        _ = await enqueueNativeInstruction(initial, text: message, sender: .cockpit)
        guard let confirmed = try await journal.lookup(initial.intentID),
              confirmed.receipt.payloadDigest == initial.payloadDigest, confirmed.text == message,
              confirmed.receipt.authorizationID == authorization,
              confirmed.receipt.authorizationScope == "worker-report" else { return }
        _ = try await workerReportAuthority(for: confirmed, launch: journal.lookup(handoff)?.receipt)
        await acceptWorkerReport(pending, record: confirmed, in: inbox)
        await orchestration?.noteWorkerReport(message, sessionIDs: [link.parent, worker])
        if (report.outcome ?? .success) == .success {
            SessionChecklistNotices.announceOpenSteps(
                SessionChecklistMonitor.shared.lists[worker], worker: worker, requesterProject: parent.project,
                toPhone: !isInFront(worker) && !isInFront(parent.id),
            )
        }
    }

    private func freshWorkerReportBrief(
        _ initial: NativeInstructionReceipt, text: String, report: DelegationReport,
        authority: CockpitSessionNoteAuthority, parent: WorkspaceSession, authorization: String,
    ) async throws -> (NativeInstructionReceipt, String) {
        var initial = initial, message = text
        // Only a fresh, unclaimed message to its own bound lead gets the acceptance brief.
        if let binding = orchestration?.projectLead(for: authority.source.projectID),
           CockpitProjectLeadHandback.belongsToLead(initial, authority: authority, binding: binding) {
            message += CockpitProjectLeadHandback.acceptanceBrief(report, authority: authority)
            // The review starts now: measure the lead's tokens from this handback, not its lifetime.
            CockpitLeadReviewCost.reset(
                for: binding.sessionID, tokens: CockpitSessionUsage.shared.reports[binding.sessionID]?.usage.total,
            )
            initial = try await makeNativeInstructionReceipt(
                intentID: initial.intentID,
                payloadIdentity: Self.workerReportPayloadIdentity(
                    intentID: initial.intentID, authorization: authorization, authority: authority,
                ), text: message, into: parent, authorizationID: authorization, authorizationScope: "worker-report",
            )
        }
        return (initial, message)
    }

    private func acceptWorkerReport(
        _ pending: PendingDelegationReport, record: NativeInstructionRecord, in inbox: DelegationInbox,
    ) async {
        let gate = leadHandbackRetryGate(pending)
        do { try await captureLeadHandback(pending, source: record, in: inbox) }
        catch let error as LeadHandbackOriginUnavailable {
            guard confirmTextOnlyReportDelivery(pending, record: record, error: error, gate: gate) else { return }
        } catch {
            noteHeldLeadHandback(record, error: error, gate: gate)
            return noteWorkerReportWait(pending, reason: "Übergabe an den Lead gehalten")
        }
        if let gate {
            LeadHandbackRetries.state.recordSuccess(gate.key)
        }
        // Persisted unknown/sending/accepted receipts are acknowledged, never requeued for replay.
        CockpitWorkerLinks.shared.queueNativeInstruction(record)
        if let worker = CockpitWorkerLinks.shared.worker(for: pending.report.delegationID),
           let link = CockpitWorkerLinks.shared.links[worker], reportStillOwed(pending.report, link: link, in: inbox),
           !supersededStopReport(pending.report, in: inbox) {
            CockpitWorkerLinks.shared.finish(worker, outcome: pending.report.outcome ?? .success)
        }
        acknowledgeOrLog(pending, in: inbox)
        CockpitWorkerReportWaits.settle(pending.report.delegationID)
        CockpitQuarantineRetry.releaseHold(pending.id)
    }
    // One log line per reason or state change; the retry waits per LeadHandbackRetryBackoff.
}
