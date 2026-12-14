import CoreDomain
import Foundation

public struct ScheduledRun: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, CaseIterable, Sendable {
        case claimed, waiting, sending, queued, accepted, working, resultSubmitted, verified
        case missed, failed, cancelled, deliveryUnknown

        public var isTerminal: Bool {
            [.verified, .missed, .failed, .cancelled].contains(self)
        }
    }

    public let id: String
    public let scheduleID: UUID
    public let scheduleRevision: Int
    public let scheduledAt: Date
    public let manualRequestID: UUID?
    /// Keep the exact dispatched contract when its recurring plan is edited later.
    public let actionSnapshot: ScheduledAction
    public let claimedAt: Date
    public var status: Status
    public var reason: String?
    public var receiptID: String?
    public var resolvedMail: MailMessageSnapshot?
    public var workPackageIDs: [OrchestrationWorkPackageID]
    public var updatedAt: Date
    public var finishedAt: Date?
    public var revision: Int

    public init(
        schedule: ScheduledAction, scheduledAt: Date, manualRequestID: UUID? = nil,
        claimedAt: Date = Date(), status: Status = .claimed,
    ) {
        scheduleID = schedule.id
        scheduleRevision = schedule.revision
        self.scheduledAt = scheduledAt
        self.manualRequestID = manualRequestID
        actionSnapshot = schedule
        self.claimedAt = claimedAt
        let milliseconds = (scheduledAt.timeIntervalSince1970 * 1000).rounded()
        let instant = milliseconds.isFinite && abs(milliseconds) < Double(Int64.max)
            ? String(Int64(milliseconds)) : "invalid-date"
        id = manualRequestID.map { "manual|" + $0.uuidString }
            ?? "\(schedule.id.uuidString)|\(schedule.revision)|" + instant
        self.status = status
        reason = nil
        receiptID = nil
        resolvedMail = nil
        workPackageIDs = []
        updatedAt = claimedAt
        finishedAt = status.isTerminal ? claimedAt : nil
        revision = 0
    }

    public func validateClaim() throws {
        try actionSnapshot.validate()
        let expected = ScheduledRun(
            schedule: actionSnapshot,
            scheduledAt: scheduledAt,
            manualRequestID: manualRequestID,
            claimedAt: claimedAt,
            status: status,
        )
        guard id == expected.id, scheduleID == actionSnapshot.id,
              scheduleRevision == actionSnapshot.revision, revision == 0,
              [.claimed, .missed].contains(status), receiptID == nil, resolvedMail == nil,
              workPackageIDs.isEmpty, updatedAt == claimedAt,
              [scheduledAt, claimedAt].allSatisfy({
                  $0.timeIntervalSince1970.isFinite && abs($0.timeIntervalSince1970) < 253_402_300_800
              }) else { throw AutomationStoreError.identityConflict }
    }
}
