import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// The decomposition contract at the lead's intake (SPAR-AC-5, D4). A bound lead already names the
/// parts; this rule makes the parts checkable: one plan from two parts on, complete contracts,
/// disjoint owned files and dependencies only on earlier parts. It adds no second plan store: the
/// parts come from the existing receipts and the existing work packages.
enum CockpitDecompositionIntake {
    /// How many parts belong to one plan: the new request plus the recorded siblings of its lead.
    static func tasks(
        _ request: DelegationRequest, siblings: [ExternalDelegationReceipt],
        workPackages: [OrchestrationWorkPackage],
    ) -> [DecompositionTask] {
        let contract = request.contract
        let own = DecompositionTask(
            delegationID: request.id, planID: request.planID,
            acceptanceCriteria: contract?.acceptanceCriteria ?? [], ownedFiles: contract?.ownedFiles ?? [],
            nonGoals: contract?.nonGoals ?? [], stopCondition: contract?.stopCondition,
            dependsOn: request.dependsOn ?? [],
        )
        let parts = siblings.filter { $0.id != request.id && $0.externalAgentID.isEmpty }
            .map { receipt in
                let package = receipt.workPackageID.flatMap { id in workPackages.first { $0.id == id } }
                // A recorded part keeps its files and dependency; its stop condition is not persisted,
                // so it is not re-judged here — it was validated when its own intake admitted it.
                return DecompositionTask(
                    delegationID: receipt.id, planID: receipt.planID,
                    acceptanceCriteria: package?.acceptanceCriteria ?? [],
                    ownedFiles: package?.writeBoundaries ?? [],
                    nonGoals: [], stopCondition: nil, dependsOn: receipt.dependsOn ?? [],
                    contractKnown: false,
                )
            }
        return [own] + parts
    }

    /// One plan's parts only: the order a plan describes, never unrelated sequential work.
    static func planParts(
        _ request: DelegationRequest, siblings: [ExternalDelegationReceipt],
        workPackages: [OrchestrationWorkPackage],
    ) -> [DecompositionTask] {
        let all = tasks(request, siblings: siblings, workPackages: workPackages)
        guard let plan = request.planID else {
            // Without a plan only the request itself counts; its siblings name their own plans.
            return [all[0]]
        }
        return all.filter { $0.planID == plan }
    }

    /// The parts a refusal is about: all plan parts plus this request's own contract.
    static func refusal(
        _ request: DelegationRequest, siblings: [ExternalDelegationReceipt],
        workPackages: [OrchestrationWorkPackage],
    ) -> DecompositionRefusal? {
        DecompositionContract.check(planParts(request, siblings: siblings, workPackages: workPackages))
    }

    /// The receipt's order tree: the plan and its parts with state and dependency.
    static func tree(
        _ request: DelegationRequest, siblings: [ExternalDelegationReceipt],
        workPackages _: [OrchestrationWorkPackage],
    ) -> [PlanTreeEntry]? {
        guard let plan = request.planID else { return nil }
        let parts = siblings.filter { $0.id != request.id && $0.planID == plan }
        var tree = parts.map { receipt in
            PlanTreeEntry(
                delegationID: receipt.id, state: receipt.state.rawValue,
                taskClass: receipt.jevRecommendation?.taskClass, ownedFiles: [],
                dependsOn: receipt.dependsOn ?? [], decision: receipt.cost?.leadDecision,
            )
        }
        tree.append(PlanTreeEntry(
            delegationID: request.id, state: ExternalDelegationReceipt.State.received.rawValue,
            taskClass: request.taskClass?.rawValue, ownedFiles: request.contract?.ownedFiles ?? [],
            dependsOn: request.dependsOn ?? [],
        ))
        return tree
    }
}

extension CockpitRootView {
    /// SPAR-AC-5 at the lead's intake, before anything is planned or stored. A part of an order that
    /// is already a plan must name that plan; the parts of one plan are checked together. Only the
    /// saving mode adds this rule; the everyday mode keeps its unchanged intake.
    func requireDecompositionContract(_ request: DelegationRequest, projectID: ProjectID) throws {
        guard orchestration?.state.settings.effectiveSpendingMode == .saving else { return }
        guard isProjectLeadDelegation(request) else { return }
        let siblings = CockpitDecompositionIntake.siblings(
            of: request, projectID: projectID, inbox: DelegationInbox.standard,
        )
        let packages = orchestration?.state.workPackages ?? []
        // From two parts of one order a plan is mandatory. A sibling that already names a plan is
        // mixed membership; two parts without any plan are the missing one (SPAR-AC-5).
        let openParts = siblings.filter(CockpitDecompositionIntake.isOpenOrderPart)
        if request.planID == nil, !openParts.isEmpty {
            if openParts.contains(where: CockpitDecompositionIntake.isOpenPlanPart) {
                throw DecompositionRefusal.mixedPlanMembership(delegation: request.id)
            }
            throw DecompositionRefusal.missingPlanID(count: openParts.count + 1)
        }
        if let refusal = CockpitDecompositionIntake.refusal(
            request, siblings: siblings, workPackages: packages,
        ) {
            throw refusal
        }
    }
}

extension CockpitDecompositionIntake {
    /// The lead's own session receipts in this project; an external agent's receipt never counts.
    static func siblings(
        of request: DelegationRequest, projectID: ProjectID, inbox: DelegationInbox,
    ) -> [ExternalDelegationReceipt] {
        inbox.recentReceipts(limit: 200).filter {
            $0.externalAgentID.isEmpty
                && $0.projectID?.caseInsensitiveCompare(projectID.rawValue.uuidString) == .orderedSame
                && $0.requesterSessionID?.caseInsensitiveCompare(request.sessionID ?? "") == .orderedSame
        }
    }

    /// A part still belongs to its order until its worker is gone or the lead accepted it. A declined
    /// or ended part is closed: it must not force the plan on later, unrelated work.
    static func isOpenPlanPart(_ receipt: ExternalDelegationReceipt) -> Bool {
        guard receipt.planID != nil else { return false }
        return isOpenOrderPart(receipt)
    }

    /// An open part of the lead's order, whether it names a plan yet or not; two of them need one.
    static func isOpenOrderPart(_ receipt: ExternalDelegationReceipt) -> Bool {
        guard receipt.externalAgentID.isEmpty,
              ![.declined, .ended, .failedStart].contains(receipt.state) else { return false }
        return receipt.cost?.leadDecision != "accepted"
    }
}
