import CockpitInboxFeature
import CoreDomain
import Foundation

/// A project without a lead has nobody the acceptance notice could reach: the report only waited in the
/// inbox and the worker believed a lead would take it (31.10.2026). The coordinator holds it in its durable
/// chat as agent information, the worker's tile says so, and the receipt names who has it.
extension ExternalReportLeadNotice {
    /// What the receipt and the worker's tile say once the coordinator holds the report. Only a lead that
    /// exists can be out: a project without one got "gerade nicht erreichbar" as a stall (TC#61).
    struct CoordinatorNotice: Equatable {
        let reason: String
        let kind: CockpitSessionNotices.Kind
        let body: String
    }

    static func coordinatorNotice(_ absence: ProjectLeadAbsence, delegationID id: String) -> CoordinatorNotice {
        let label = absence.label
        return CoordinatorNotice(
            reason: String(localized: "\(label); das Ergebnis liegt beim Orchestrator.", bundle: .main),
            kind: absence.isOutage ? .stalled : .openSteps,
            body: String(localized: "\(label); der Orchestrator hat die Rückgabe \(id) übernommen.", bundle: .main),
        )
    }

    /// The reason builds before TC#61 wrote for every project, with or without a lead.
    static func isLegacyAlarm(_ reason: String?) -> Bool {
        reason == "Projekt-Lead gerade nicht erreichbar; das Ergebnis liegt beim Orchestrator."
            || reason == String(
                localized: "Projekt-Lead gerade nicht erreichbar; das Ergebnis liegt beim Orchestrator.", bundle: .main,
            )
    }

    @MainActor static var legacyAlarmsRelabelled = false
}

extension CockpitRootView {
    func handExternalReportToCoordinator(
        _ pending: PendingDelegationReport, receipt: ExternalDelegationReceipt, in inbox: DelegationInbox,
    ) async {
        guard let orchestration else { return }
        let report = pending.report
        let id = Self.globalWorkerReportMessageID(pending.id)
        let digest = Self.nativeInstructionPayloadDigest(
            payloadIdentity: "worker-report-file/v1", text: pending.data.base64EncodedString(),
        )
        let origin = receipt.sessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
        let absence = externalReportProject(receipt).flatMap(projectLeadAbsence) ?? .noLead
        do {
            if try await orchestration.persistedWorkerReport(id: id) == nil {
                try inbox.requireUnchangedReport(pending)
                try await orchestration.noteWorkerReportDurably(
                    id: id, text: Self.coordinatorReportText(report, receipt: receipt, absence: absence),
                    originSessionID: origin,
                    fileDigest: digest, fileName: pending.id, sessionIDs: [origin],
                )
                noteExternalReportWithoutLead(report, origin: origin, absence: absence, in: inbox)
            }
            try await orchestration.acknowledgeWorkerReport(id: id, fileDigest: digest, fileName: pending.id) {
                try inbox.acknowledgeReport(pending)
            }
        } catch {
            CockpitOrchestrationLog.logger.error(
                "external report retained, durable chat not confirmed: \(pending.id, privacy: .public)",
            )
        }
    }

    private func noteExternalReportWithoutLead(
        _ report: DelegationReport, origin: SessionID?, absence: ProjectLeadAbsence, in inbox: DelegationInbox,
    ) {
        let id = report.delegationID
        let notice = ExternalReportLeadNotice.coordinatorNotice(absence, delegationID: id)
        let why = absence.label
        CockpitOrchestrationLog.logger.notice(
            "external delegation \(id, privacy: .public) report: taken by coordinator (\(why, privacy: .public))",
        )
        if var current = inbox.agentReceipt(id: id) {
            current.reason = notice.reason
            try? inbox.save(current)
        }
        guard let origin else { return }
        CockpitSessionNotices.post(.init(
            kind: notice.kind, title: String(localized: "Ergebnis beim Orchestrator", bundle: .main), body: notice.body,
        ), sessionID: origin)
    }

    /// Receipts of projects without a lead still carry the false alarm of earlier builds; they get the
    /// true reason once per run, as soon as the lead bindings and the completion observation are loaded.
    func relabelLegacyExternalReportAlarms(in inbox: DelegationInbox) {
        guard !ExternalReportLeadNotice.legacyAlarmsRelabelled, let orchestration,
              let observation = CockpitLeadHandbackObservation.snapshot else { return }
        var unresolved = false
        for receipt in observation.reportedReceipts where ExternalReportLeadNotice.isLegacyAlarm(receipt.reason) {
            // A receipt without a project has no lead to tell apart; it keeps its text instead of
            // holding the pass open for good.
            guard let project = externalReportProject(receipt) else { continue }
            guard let present = orchestration.projectLeadPresence(for: project) else {
                unresolved = true
                continue
            }
            guard !present, var current = inbox.agentReceipt(id: receipt.id),
                  ExternalReportLeadNotice.isLegacyAlarm(current.reason) else { continue }
            current.reason = ExternalReportLeadNotice.coordinatorNotice(.noLead, delegationID: receipt.id).reason
            if (try? inbox.save(current)) == nil {
                unresolved = true
            }
        }
        ExternalReportLeadNotice.legacyAlarmsRelabelled = !unresolved
    }

    private static func coordinatorReportText(
        _ report: DelegationReport, receipt: ExternalDelegationReceipt, absence: ProjectLeadAbsence,
    ) -> String {
        let agent = receipt.externalAgentID.isEmpty ? "unbekannt" : receipt.externalAgentID
        let result = WorkerResultMessage.render(
            delegationID: report.delegationID, provider: receipt.provider ?? "unbekannt",
            outcome: report.outcome ?? .success, summary: report.summary, path: report.path,
            nextStep: report.nextStep,
        )
        return CockpitRelayFence.fittingPrefix(
            "[Cockpit] Externe Delegation von \(agent), \(absence.label); das Ergebnis liegt hier.\n"
                + result,
            maxCharacters: chatLimit,
        )
    }
}
