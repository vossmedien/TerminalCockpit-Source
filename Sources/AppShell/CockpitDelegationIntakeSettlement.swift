import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// TC#135: how a decided delegation ends its plan intake. The lead's acceptance of a successful report verifies
/// it; an accepted failed, timed-out or cancelled run and a start declined before any session existed cancel it
/// (as `cancelDelegationIntake` does live). A requested change, an external delivery gate, an undecided report
/// and a worker that may still report leave it open.
struct DelegationIntakeSettlement: Equatable {
    let status: OrchestrationWorkPackageStatus
    let reason: String
    let evidence: [String]

    static func of(_ receipt: ExternalDelegationReceipt) -> Self? {
        switch receipt.state {
        case .declined where receipt.sessionID == nil && receipt.threadID == nil:
            return .init(
                status: .cancelled, reason: "Delegation nicht gestartet: " + (receipt.reason ?? "abgelehnt"),
                evidence: ["delegation-declined:" + receipt.id],
            )
        case .reported:
            guard receipt.cost?.leadDecision == LeadHandbackDecision.Outcome.accepted.rawValue,
                  let report = receipt.report else { return nil }
            let evidence = ["delegation-report:" + receipt.id, "lead-decision:accepted"]
            guard DelegationOutcome(reported: report.outcome) == .success else {
                return .init(
                    status: .cancelled,
                    reason: "Lead hat den Report (\(report.outcome)) angenommen; das Paket ist nicht erfüllt.",
                    evidence: evidence,
                )
            }
            return .init(status: .verified, reason: "Lead hat den Textreport angenommen.", evidence: evidence)
        default:
            return nil
        }
    }
}

extension CockpitRootView {
    /// Settles the plan intake of one decided delegation through the current binding of the intake's project.
    /// With `lead`, only when that session is the binding's lead. False when nothing moved.
    @discardableResult
    static func settleDelegationIntake(
        _ id: String, controller: OrchestrationController, inbox: DelegationInbox, lead: String? = nil,
    ) async -> Bool {
        guard let receipt = inbox.externalReceipt(id: id) else { return false }
        return await settleDelegationIntake(receipt, controller: controller, lead: lead)
    }

    static func settleDelegationIntake(
        _ receipt: ExternalDelegationReceipt, controller: OrchestrationController, lead: String? = nil,
    ) async -> Bool {
        guard let settlement = DelegationIntakeSettlement.of(receipt),
              let package = controller.state.workPackages.first(where: {
                  $0.status == .planned && $0.sourceReferences.contains("delegation:" + receipt.id)
              }),
              let binding = controller.projectLead(for: package.owner.projectID),
              lead.map({ binding.sessionID.rawValue.uuidString.caseInsensitiveCompare($0) == .orderedSame }) ?? true
        else { return false }
        return await controller.settleDelegationIntake(
            delegationID: receipt.id, leadBinding: binding, status: settlement.status,
            reason: settlement.reason, evidence: settlement.evidence,
        )
    }
}
