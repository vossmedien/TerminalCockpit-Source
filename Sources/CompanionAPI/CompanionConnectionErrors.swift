import Foundation

/// Keeps a failed push subscription visible even when a later CloudKit data fetch succeeds.
/// A cancelled operation is no failure: a newer start or refresh replaced it and reports its own result.
public struct CompanionConnectionErrors {
    private var prepareError: String?

    public init() {}

    public mutating func recordPrepareSuccess() {
        prepareError = nil
    }

    public mutating func recordPrepareFailure(_ error: Error) {
        guard !Self.isCancellation(error) else { return }
        prepareError = error.localizedDescription
    }

    public func afterRefresh(_ error: Error? = nil) -> String? {
        error.flatMap { Self.isCancellation($0) ? nil : $0.localizedDescription } ?? prepareError
    }

    /// Swift task cancellation or CloudKit's `CKError.operationCancelled` (code 20).
    static func isCancellation(_ error: Error) -> Bool {
        guard !(error is CancellationError) else { return true }
        let error = error as NSError
        return error.domain == "CKErrorDomain" && error.code == 20
    }
}
