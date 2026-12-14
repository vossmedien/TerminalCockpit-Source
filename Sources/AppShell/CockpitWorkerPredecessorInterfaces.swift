import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// The `provides` lines of the delegations this one depends on; they are accepted before it starts (D3).
    /// The brief's context block, led by what the accepted predecessors provide.
    static func withPredecessorInterfaces(_ context: String?, of delegation: String) -> String? {
        let section = WorkerBrief.predecessorSection(predecessorInterfaces(of: delegation))
        let parts = [section, context].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    static func predecessorInterfaces(of delegation: String) -> [(delegationID: String, provides: [String])] {
        let inbox = DelegationInbox.standard
        return (inbox.sessionReceipt(id: delegation)?.dependsOn ?? []).compactMap { id in
            inbox.sessionReceipt(id: id)?.provides.map { (id, $0) }
        }
    }
}
