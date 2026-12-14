import CoreDomain
import Foundation

extension OrchestrationController {
    /// Native completion and a coordinator's judgement cannot replace package acceptance.
    /// Tasks without packages keep their existing completion contract.
    func completionBlocker(for taskID: OrchestrationTaskID) -> String? {
        switch OrchestrationWorkPackageAcceptance(
            parentTaskID: taskID, packages: state.workPackages, decisions: state.journal,
        ) {
        case .none, .accepted:
            nil
        case let .pending(verified, total), let .blocked(verified, total, _):
            String(
                localized: """
                Elternabschluss wartet auf die fachliche Abnahme aller Arbeitspakete \
                (\(verified)/\(total) verifiziert).
                """,
                bundle: .main,
            )
        }
    }

    func completionStatus(_ status: OrchestrationTaskStatus, for taskID: OrchestrationTaskID)
        -> OrchestrationTaskStatus {
        status == .completed && completionBlocker(for: taskID) != nil ? .waiting : status
    }

    func requireCompletionAcceptance(_ decision: OrchestrationDecision) throws {
        guard decision.actionKind == .completion, let reason = completionBlocker(for: decision.taskID)
        else { return }
        throw OrchestrationCompletionError(reason: reason)
    }

    static func deliveryRefused(_ error: any Error) -> Bool {
        error is OrchestrationError || error is OrchestrationCompletionError
    }

    /// A revised parent reopens business acceptance, not the native execution. Keep its immutable
    /// result provenance and active child link; in-flight and unknown writers are not demoted.
    func invalidateParentPackageAcceptance(taskID: OrchestrationTaskID) {
        let now = Date()
        let autonomousIDs = Set(state.journal.filter { $0.taskID == taskID }
            .compactMap(\.independentWork).filter { $0.state != .cancelled }.map(\.workPackageID))
        for index in state.workPackages.indices where state.workPackages[index].parentTaskID == taskID
            || autonomousIDs.contains(state.workPackages[index].id) {
            guard [.integrated, .verified].contains(state.workPackages[index].status) else { continue }
            state.workPackages[index].status = .resultSubmitted
            state.workPackages[index].statusReason = String(
                localized: """
                Elternauftrag, Kriterien oder Abhängigkeiten verändert; bisherige Belege \
                benötigen eine neue fachliche Abnahme.
                """,
                bundle: .main,
            )
            if state.workPackages[index].revision < Int.max {
                state.workPackages[index].revision += 1
            }
            state.workPackages[index].updatedAt = now
        }
    }
}

/// An authorization refusal before the native effect is safe to cancel, never delivery-unknown.
struct OrchestrationCompletionError: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? {
        reason
    }
}
