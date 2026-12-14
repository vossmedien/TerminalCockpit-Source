import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    /// Slot contract (TC#81): the commit only touches inbox files, under the inbox's writer lock, which compares
    /// the report's bytes with the ones read (`requireUnchangedReport`) before it records anything. It runs off
    /// the main actor; a report replaced since the listing throws `changed` and nothing is recorded. In build 1909
    /// the commits of 67 retained reports, retried under the backoff, took ~0.5 % of the main thread.
    nonisolated static func commitSessionReport(
        _ pending: PendingDelegationReport, in inbox: DelegationInbox,
    ) async throws {
        try await Task.detached(priority: .utility) {
            try inbox.commitPendingReport(pending) { _ = inbox.recordSessionReport(pending.report) }
        }.value
    }
}
