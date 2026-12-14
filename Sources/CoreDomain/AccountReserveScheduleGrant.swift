import Foundation

/// The existing scheduler run and lease that must still authorize the reserve SQL effect.
public struct AccountReserveScheduleGrant: Equatable, Sendable {
    public let runID: String
    public let runRevision: Int
    public let scheduleRevision: Int
    public let ownerID: UUID

    public init(runID: String, runRevision: Int, scheduleRevision: Int, ownerID: UUID) {
        self.runID = runID
        self.runRevision = runRevision
        self.scheduleRevision = scheduleRevision
        self.ownerID = ownerID
    }
}
