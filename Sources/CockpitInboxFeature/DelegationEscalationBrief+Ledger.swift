import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

public extension DelegationEscalationBrief {
    /// The newest change request of the line's earlier members, from the lead's handback ledger.
    /// Without one the brief says where to look instead of inventing a finding.
    static func from(
        line: DelegationLine, handbacks: [LeadHandbackReceipt], from: DelegationTaskClass, to: DelegationTaskClass,
    ) -> Self {
        let members = Set(line.members.map(\.delegationID))
        let requested = handbacks.filter { members.contains($0.delegationID) }
            .compactMap { receipt in
                receipt.decisions.last { $0.outcome == .changesRequested }.map { (receipt, $0) }
            }
            .max { $0.0.reportedAt < $1.0.reportedAt }
        guard let (receipt, decision) = requested else {
            let previous = line.members.last?.delegationID ?? line.root
            return .init(
                previousDelegation: previous, fromClass: from, toClass: to,
                reviewFinding: "Kein Reviewbefund im Handback-Ledger; Lead-Entscheidungen der Linie "
                    + "\(line.root) lesen.",
                diffReference: "Branch/Worktree der Delegation \(previous)", testOutput: [],
            )
        }
        let finding = clip(decision.reason, 600) + " – nächste Handlung laut Lead: " + clip(decision.nextAction, 300)
        let diff = "\(receipt.origin.workingDirectory) @ \(receipt.sourceRevision) (Diff gegen den Merge-Base mit main)"
        let tests = (decision.evidence + receipt.evidence).prefix(8).map { clip($0, 300) }
        return .init(
            previousDelegation: receipt.delegationID, fromClass: from, toClass: to,
            reviewFinding: finding, diffReference: diff, testOutput: Array(tests),
        )
    }

    private static func clip(_ text: String, _ count: Int) -> String {
        text.count > count ? String(text.prefix(count - 1)) + "…" : text
    }
}
