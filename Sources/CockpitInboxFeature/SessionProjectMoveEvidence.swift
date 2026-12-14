import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// An immutable projection of the existing inbox, never an independent authority store.
public struct SessionProjectMoveEvidence: Sendable {
    public let receipts: [SessionProjectMoveReceipt]
    public let reported: [String: ExternalDelegationReceipt]
    let pendingReports: [String]

    public func requireNoPendingReport(delegation: String) throws {
        guard !pendingReports.contains(where: {
            $0.hasPrefix("report-" + delegation + "-") && $0.hasSuffix(".json")
        }) else { throw SessionProjectMoveError.pendingInput }
    }
}
