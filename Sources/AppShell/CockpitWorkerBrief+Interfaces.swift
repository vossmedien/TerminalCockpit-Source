import CoreDomain
import Foundation

/// Plan interfaces in a worker brief: what the worker provides and needs, and what its accepted
/// predecessors delivered (ADR 0040).
extension WorkerBrief {
    static func interfaceLines(_ contract: DelegationContract) -> [String] {
        let provided = contract.provides.map {
            ["Du lieferst diese Schnittstellen (Name genau so im Code verwenden):"] + $0.map { "- \($0)" }
        }
        let required = contract.requires.map {
            ["Du setzt diese Schnittstellen anderer Teilaufträge voraus; nutze sie, baue sie nicht nach:"]
                + $0.map { "- \($0)" }
        }
        return (provided ?? []) + (required ?? [])
    }

    /// What the accepted predecessors of a dependent delivered, so it builds on their names, not its own.
    static func predecessorSection(_ predecessors: [(delegationID: String, provides: [String])]) -> String? {
        let listed = predecessors.filter { !$0.provides.isEmpty }
        guard !listed.isEmpty else { return nil }
        let lines = listed.flatMap { entry in entry.provides.map { "- \($0) (aus \(entry.delegationID))" } }
        return (["Abgenommene Vorgänger liefern (nutze diese Namen und Bedeutungen unverändert):"] + lines)
            .joined(separator: "\n")
    }
}
