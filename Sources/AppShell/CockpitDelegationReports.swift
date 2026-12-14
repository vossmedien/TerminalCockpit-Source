import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// Handback evidence stays in the existing report journal; it is not a native Goal transition.
enum CockpitProjectLeadHandback {
    static let waitingDetail = "Abnahme/Lead zuständig"

    static func belongsToLead(
        _ receipt: NativeInstructionReceipt, authority: CockpitSessionNoteAuthority, binding: ProjectLeadBinding,
    ) -> Bool {
        receipt.authorizationScope == "worker-report" && recipientMatches(
            receipt,
            authority: authority,
            binding: binding,
        )
            && authority.source.sessionID == binding.sessionID
            && authority.source.projectID == binding.projectID
            && authority.launchPlan.parentSessionID == binding.sessionID
            && authority.handoff.intentID == "worker-handoff:" + authority.delegationID
    }

    /// Already accepted historical input is not resent after a proven transfer of the same parent.
    /// The caller verifies captured authority against live predecessor evidence before using it.
    private static func recipientMatches(
        _ receipt: NativeInstructionReceipt, authority: CockpitSessionNoteAuthority, binding: ProjectLeadBinding,
    ) -> Bool {
        if binding.owns(receipt.target) {
            return true
        }
        return [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
            && receipt.target.sessionID == authority.source.sessionID
            && receipt.target.projectID == authority.source.projectID
            && receipt.target.accountID == authority.source.accountID
            && receipt.target.threadID == authority.source.threadID
    }

    /// A report may be source-ready or parked. Its outcome is not the lead's delivery acceptance.
    static func acceptanceBrief(_ report: DelegationReport, authority: CockpitSessionNoteAuthority) -> String {
        "\n\nAbnahme/Lead zuständig: Prüfe jetzt den konkreten Workerstand gegen den ursprünglichen Vertrag. "
            + "Ein Source- oder Meilenstein-PASS ist kein Liefer-PASS. Artefakt: \(report.path ?? "nicht angegeben"). "
            + "Offene Abnahmen und nächster Schritt: \(report.nextStep ?? "im Originalbericht prüfen").\n"
            + "Bestehender Worker: \(authority.target.sessionID.rawValue.uuidString), "
            + "Thread \(authority.target.threadID ?? ""), Account \(authority.target.accountID.rawValue.uuidString), "
            + "Delegation \(authority.delegationID), Originalauftrag \(authority.handoff.intentID). "
            + "Übernimm den nächsten ausführbaren Audit-, Integrations- oder Ressourcenschritt und antworte dem "
            + "Worker über cockpit_note mit konkretem Artefakt, Owner und nächster Handlung. "
            + "Für ein blockiertes Goal zuerst dessen unveränderte createdAt-Bindung prüfen. "
            + "Vorhandene ParkItems beim konkreten Ereignis wiederaufnehmen; keine unveränderten Warteturns, "
            + "keinen zweiten Report, keine Ersatzsession und kein pauschales Goal-Resume. "
            + "Nutzerstopps, Accounts, Grants und Reserven bleiben verbindlich. "
            + "Den globalen Orchestrator nur bei einer im Projekt unlösbaren Zuständigkeitsgrenze einschalten."
    }

    /// A delegation can hold two reports (a stop's end report, then the reopened worker's own, TC#55): the
    /// newest decides. A report's rejected original and its copies all belong to the lead after a rebind, in
    /// no defined journal order (TC#148): a delivered receipt decides, the earliest of several; else a copy.
    /// Of several reports, one left only as copies has no provable age: nil keeps the acceptance open.
    /// Order is read over all of the delegation's receipts; only one that `belongs` to the lead can decide.
    static func authoritativeReceipt(
        among receipts: [NativeInstructionReceipt],
        where belongs: (NativeInstructionReceipt) -> Bool = { _ in true },
    ) -> NativeInstructionReceipt? {
        let reports = Dictionary(grouping: receipts, by: reportID)
        guard reports.count == 1 || reports.allSatisfy({ id, group in group.contains { $0.intentID == id } })
        else { return nil }
        let newest = reports.max { lhs, rhs in
            (firstQueued(lhs.value), lhs.key) < (firstQueued(rhs.value), rhs.key)
        }
        return newest?.value.filter(belongs).min { selectionRank($0) < selectionRank($1) }
    }

    /// The intent without its transfer suffixes.
    private static func reportID(_ receipt: NativeInstructionReceipt) -> String {
        var id = receipt.intentID
        while let suffix = ["@rebound", "@handed-off"].first(where: { id.hasSuffix($0) }) {
            id.removeLast(suffix.count)
        }
        return id
    }

    /// A copy is queued later than the report it carries, so a report's age is its earliest receipt's.
    private static func firstQueued(_ receipts: [NativeInstructionReceipt]) -> Date {
        receipts.map(\.queuedAt).min() ?? .distantPast
    }

    private static func selectionRank(_ receipt: NativeInstructionReceipt) -> (Int, Int, Date, String) {
        let delivered = provesDelivery(receipt)
        let superseded = !delivered && reportID(receipt) == receipt.intentID
        return (delivered ? 0 : 1, superseded ? 1 : 0, receipt.updatedAt, receipt.intentID)
    }

    /// A native turn took this input; typed, unclear or rejected receipts prove nothing.
    static func provesDelivery(_ receipt: NativeInstructionReceipt) -> Bool {
        [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
            && receipt.nativeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func acceptsCampaignResult(
        reportedAt: Date?, resultAt: Date, receipt: NativeInstructionReceipt?,
    ) -> Bool {
        guard let reportedAt, let receipt, reportedAt <= resultAt, receipt.updatedAt <= resultAt,
              provesDelivery(receipt) else { return false }
        return true
    }
}

@MainActor
private enum ProjectLeadHandbackAnnotation {
    static var inFlight = Set<String>()
}

extension CockpitRootView {
    func hasWaitingProjectLeadHandback(_ binding: ProjectLeadBinding) -> Bool {
        NativeInstructionJournal.shared.waitingRecords().contains { record in
            // Other scopes never verify as a report; skip their decode and digest (asked per project).
            guard record.receipt.authorizationScope == "worker-report",
                  let authority = try? workerReportAuthority(for: record, logging: false) else { return false }
            return CockpitProjectLeadHandback.belongsToLead(record.receipt, authority: authority, binding: binding)
        }
    }

    /// Only the already bound report is annotated. No new input, launch, or Goal update is made.
    func markWaitingProjectLeadHandbacks() async {
        let journal = NativeInstructionJournal.shared
        for record in journal.waitingRecords() where record.receipt.authorizationScope == "worker-report" {
            guard let authority = try? workerReportAuthority(for: record, logging: false),
                  let binding = orchestration?.projectLead(for: authority.source.projectID),
                  CockpitProjectLeadHandback.belongsToLead(record.receipt, authority: authority, binding: binding),
                  record.receipt.detail?.hasPrefix(CockpitProjectLeadHandback.waitingDetail) != true,
                  ProjectLeadHandbackAnnotation.inFlight.insert(record.receipt.intentID).inserted else { continue }
            defer { ProjectLeadHandbackAnnotation.inFlight.remove(record.receipt.intentID) }
            let suffix = record.receipt.detail.map { " · " + $0 } ?? ""
            _ = try? await journal.transition(
                record.receipt.intentID, to: .waiting,
                detail: CockpitProjectLeadHandback.waitingDetail + suffix,
            )
        }
    }

    /// A result written before the lead received the worker's evidence cannot finish its campaign.
    /// Missing/pruned evidence keeps acceptance open; it never authorizes replay or a replacement.
    func campaignWorkerHandbacksReceived(
        binding: ProjectLeadBinding, since dispatchedAt: Date, resultAt: Date,
    ) -> Bool {
        let journal = NativeInstructionJournal.shared
        for link in CockpitWorkerLinks.shared.links.values
            where link.parent == binding.sessionID && link.startedAt >= dispatchedAt {
            guard link.reported else { return false }
            var receipts: [NativeInstructionReceipt] = [], owned = Set<UUID>()
            for record in journal.records.values where record.receipt.authorizationScope == "worker-report" {
                guard let authority = try? verifiedWorkerReportAuthority(record, logging: false),
                      authority.delegationID == link.delegationID else { continue }
                receipts.append(record.receipt)
                if CockpitProjectLeadHandback.belongsToLead(record.receipt, authority: authority, binding: binding) {
                    owned.insert(record.receipt.receiptID)
                }
            }
            let receipt = CockpitProjectLeadHandback.authoritativeReceipt(among: receipts) {
                owned.contains($0.receiptID)
            }
            guard CockpitProjectLeadHandback.acceptsCampaignResult(
                reportedAt: link.reportedAt, resultAt: resultAt, receipt: receipt,
            ) else { return false }
        }
        return true
    }
}
