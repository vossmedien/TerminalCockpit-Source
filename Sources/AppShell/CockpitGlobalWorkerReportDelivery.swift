import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// Global/chat workers keep their actual recipient; they do not impersonate a native parent.
    /// Every pass is a delivery attempt; what it still waits for is named once (TC#65).
    func deliverGlobalWorkerReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async {
        var stage = CockpitGlobalReportWait.Stage.chat
        do {
            guard let orchestration else { throw CockpitGlobalReportWait.Held.coordinatorNotConnected }
            let report = pending.report
            let id = Self.globalWorkerReportMessageID(pending.id)
            let digest = Self.nativeInstructionPayloadDigest(
                payloadIdentity: "worker-report-file/v1", text: pending.data.base64EncodedString(),
            )
            let stored = try await orchestration.persistedWorkerReport(id: id)
            let worker = CockpitOrchestratorWorkers.all()[report.delegationID]
            if let stored {
                guard stored.workerReportFileDigest == digest, stored.provenance == .externalAgentInformation,
                      stored.role == .coordinator, stored.nativeReplyBinding == nil,
                      worker.map({ stored.originSessionID == $0.tile.map(SessionID.init(rawValue:)) }) ?? true
                else { throw CockpitGlobalReportWait.Held.storedReportDiffers }
            } else {
                guard let worker else {
                    try Self.retireOrphanedReport(pending, in: inbox, now: .now)
                    CockpitGlobalReportWait.settle(pending.id, delegation: report.delegationID)
                    return
                }
                try await noteGlobalWorkerReport(pending, worker: worker, id: id, digest: digest, in: inbox)
            }
            stage = .leadTakeover
            do {
                try await captureGlobalLeadHandback(pending, in: inbox)
            } catch where CockpitGlobalReportWait.leadTakeoverImpossible(error, report: report, now: .now)
                && Self.hasNoLeadHandback(report, in: inbox) {
                try await keepWithCoordinator(pending, id: id, digest: digest, in: inbox)
                return
            }
            stage = .acknowledgement
            try await acknowledgeGlobalWorkerReport(pending, in: inbox, worker: worker, digest: digest)
            CockpitGlobalReportWait.settle(pending.id, delegation: report.delegationID)
        } catch {
            let delegation = pending.report.delegationID
            CockpitGlobalReportWait.note(pending.id, delegation: delegation, stage: stage, error: error)
        }
    }

    /// Only the lead's native takeover never came. The chat note is unpinned now, so the exact bytes go
    /// to `quarantine/` instead of being deleted (TC#137).
    private func keepWithCoordinator(
        _ pending: PendingDelegationReport, id: UUID, digest: String, in inbox: DelegationInbox,
    ) async throws {
        guard let orchestration else { throw CockpitGlobalReportWait.Held.coordinatorNotConnected }
        let delegation = pending.report.delegationID
        try await orchestration.acknowledgeWorkerReport(id: id, fileDigest: digest, fileName: pending.id) {
            try inbox.quarantineReport(pending)
            _ = CockpitOrchestratorWorkers.claim(delegation)
        }
        CockpitOrchestrationLog.logger.notice(
            "Global worker report \(delegation, privacy: .public) stays with the coordinator: no lead takeover",
        )
        CockpitGlobalReportWait.settle(pending.id, delegation: delegation)
    }

    /// No handback package exists for this report; an unreadable one counts as present.
    static func hasNoLeadHandback(_ report: DelegationReport, in inbox: DelegationInbox) -> Bool {
        do { return try inbox.leadHandback(for: report) == nil } catch { return false }
    }

    /// A report without any binding left (no worker link, no global worker) has no provable recipient:
    /// its binding was retired before the report went out (`CockpitWorkerLinks.retain` until 20.11.2026).
    /// After `orphanGrace` its exact bytes move to `quarantine/`, kept for review, instead of being
    /// retried and logged as `worker_unknown` by every pass and every launch. A younger one waits.
    static func retireOrphanedReport(
        _ pending: PendingDelegationReport, in inbox: DelegationInbox, now: Date,
    ) throws {
        guard now.timeIntervalSince(pending.report.createdAt) >= CockpitGlobalReportWait.orphanGrace else {
            throw CockpitGlobalReportWait.Held.workerUnknown
        }
        try inbox.quarantineReport(pending)
        CockpitOrchestrationLog.logger.notice(
            "worker report \(pending.id, privacy: .public) quarantined: worker binding retired before delivery",
        )
    }

    private func noteGlobalWorkerReport(
        _ pending: PendingDelegationReport, worker: OrchestratorWorker, id: UUID, digest: String,
        in inbox: DelegationInbox,
    ) async throws {
        guard let orchestration else { throw CockpitGlobalReportWait.Held.coordinatorNotConnected }
        let report = pending.report
        try await requireGlobalWorkerMoveOrigin(worker, delegation: report.delegationID)
        let rendered = WorkerResultMessage.render(
            delegationID: report.delegationID, provider: worker.provider, outcome: report.outcome ?? .success,
            summary: report.summary, path: report.path ?? worker.place, nextStep: report.nextStep,
            inChat: worker.isChat == true,
        )
        let message = CockpitRelayFence.fittingPrefix(rendered, maxCharacters: Self.chatLimit)
        let origin = worker.tile.map(SessionID.init(rawValue:))
        // Old/recovered bindings may already have lost a receipt, including after clearChat.
        guard worker.retainsPendingReportHistory == true else { throw CockpitGlobalReportWait.Held.noReportHistory }
        try inbox.requireUnchangedReport(pending)
        try await orchestration.noteWorkerReportDurably(
            id: id, text: message, originSessionID: origin, fileDigest: digest, fileName: pending.id,
            sessionIDs: [origin],
        )
    }

    private func captureGlobalLeadHandback(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async throws {
        guard let launch = try await NativeInstructionJournal.shared
            .lookup("worker-handoff:" + pending.report.delegationID)
        else { throw LeadHandbackError.conflict }
        try await captureLeadHandback(
            pending,
            source: launch,
            in: inbox,
            globalReportID: Self.globalWorkerReportMessageID(pending.id),
        )
        guard let receipt = try inbox.leadHandback(for: pending.report),
              let accepted = try await NativeInstructionJournal.shared.lookup(
                  "lead-handback:review:\(receipt.reportDigest):\(receipt.reportedRevision)",
              ), [.accepted, .resultSubmitted, .verified].contains(accepted.receipt.phase)
        else { throw LeadHandbackError.busy } // Keep the existing chat pin until native takeover is durable.
    }

    private func acknowledgeGlobalWorkerReport(
        _ pending: PendingDelegationReport, in inbox: DelegationInbox, worker: OrchestratorWorker?, digest: String,
    ) async throws {
        guard let orchestration else { throw PendingDelegationReport.Failure.changed }
        if let worker {
            try await requireGlobalWorkerMoveOrigin(worker, delegation: pending.report.delegationID)
        }
        try await orchestration.acknowledgeWorkerReport(
            id: Self.globalWorkerReportMessageID(pending.id), fileDigest: digest, fileName: pending.id,
        ) {
            guard CockpitOrchestratorWorkers.all()[pending.report.delegationID] == worker else {
                throw PendingDelegationReport.Failure.changed
            }
            if let worker {
                try CockpitSessionProjectMoveGlobalOrigin.requireNoPendingMove(
                    worker, moves: CockpitSessionProjectMoveControl.requireEvidence().receipts,
                )
            }
            try inbox.acknowledgeReport(pending)
            _ = CockpitOrchestratorWorkers.claim(pending.report.delegationID)
        }
    }

    /// A crash after file removal but before the release save leaves a harmless persisted pin.
    /// Reconcile only that exact immutable basename, never a swallowed inbox-listing failure.
    func reconcileGlobalWorkerReportAcknowledgements(in inbox: DelegationInbox) async {
        guard let orchestration else { return }
        let names = orchestration.pendingWorkerReportAcknowledgements.compactMap(\.workerReportFileName)
        guard !names.isEmpty else { return }
        // Slot contract (TC#81): each check lists the whole inbox folder (thousands of files); the listing runs
        // off the main actor. Only a name read as absent is checked again, on the main actor, before and inside
        // the acknowledgement; a report that came back in between keeps its pin.
        let absent = await Self.absentReportNames(names, in: inbox)
        for message in orchestration.pendingWorkerReportAcknowledgements {
            guard let name = message.workerReportFileName, let digest = message.workerReportFileDigest,
                  absent.contains(name), Self.globalWorkerReportMessageID(name) == message.id else { continue }
            do {
                try inbox.requireReportAbsent(named: name)
                try await orchestration.acknowledgeWorkerReport(
                    id: message.id, fileDigest: digest, fileName: name,
                ) { try inbox.requireReportAbsent(named: name) }
            } catch { continue }
        }
    }

    /// The report names absent from the inbox folder, read off the main actor; an invalid name is never absent.
    nonisolated static func absentReportNames(_ names: [String], in inbox: DelegationInbox) async -> Set<String> {
        await Task.detached(priority: .utility) {
            Set(names.filter { (try? inbox.requireReportAbsent(named: $0)) != nil })
        }.value
    }

    static func globalWorkerReportMessageID(_ basename: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(("cockpit-global-worker-report/v1|" + basename).utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }

    static var chatLimit: Int {
        OrchestrationChatMessage.maximumTextLength
    }
}
