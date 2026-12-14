import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// One advisory lock shared by the `cockpit_report` writer and the app's first binding to a report.
/// While the receipt holds no report, the writer may still replace the undelivered file; once the
/// app recorded the exact bytes under this lock, those bytes are final and are delivered exactly once.
public extension DelegationInbox {
    func withReportWriterLock<Value>(_ body: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let lock = directory.appending(path: "worker-reports.lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw OrchestratorMessageError.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw OrchestratorMessageError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// The app binds itself to the unchanged file before any claim. A receipt that exists afterwards
    /// must hold a report, otherwise the writer could still replace bytes the app already started on.
    /// A delegation without a receipt keeps that boundary in its bound mark instead.
    func commitPendingReport(_ pending: PendingDelegationReport, record: () -> Void) throws {
        try withReportWriterLock {
            try requireUnchangedReport(pending)
            record()
            if let receipt = externalReceipt(id: pending.report.delegationID) {
                guard receipt.report != nil else { throw PendingDelegationReport.Failure.changed }
                return
            }
            try writeBoundReport(pending)
            guard boundReport(id: pending.report.delegationID)?.bodyDigest
                == DelegationReportBody.digest(pending.report)
            else { throw PendingDelegationReport.Failure.changed }
        }
    }
}
