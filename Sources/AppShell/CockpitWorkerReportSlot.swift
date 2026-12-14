import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    nonisolated static func commitSessionReport(
        _ pending: PendingDelegationReport, in inbox: DelegationInbox,
    ) async throws {
        try await Task.detached(priority: .utility) {
            try inbox.commitPendingReport(pending) { _ = inbox.recordSessionReport(pending.report) }
        }.value
    }
}
