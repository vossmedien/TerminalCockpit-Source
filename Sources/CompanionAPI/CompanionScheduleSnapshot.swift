import Foundation

/// Read-only projection of the existing host schedule; unknown kinds/statuses remain displayable.
public struct CompanionScheduleSnapshot: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let revision: Int
    public let authorityID: UUID
    public let title: String
    public let instruction: String
    public let targetKind: String
    public let targetProjectID: UUID?
    public let target: CompanionSessionBinding?
    public let rule: CompanionScheduleRule
    public let timeZoneID: String
    public let status: String
    public let observedAt: Date
    public var nextRunAt: Date?
    public var waitReason: String?
    public var supportedOperations: [String]?
    public var runs: [CompanionScheduleRunSnapshot]?
    /// Stored target identity remains visible even when no fresh F/B observation is available.
    public var targetSessionID: UUID?
    public var targetAccountID: UUID?
    public var targetThreadID: String?
    public var targetProvider: String?
    public var source: String?

    public init(
        id: UUID, revision: Int, authorityID: UUID, title: String, instruction: String,
        targetKind: String, targetProjectID: UUID?, target: CompanionSessionBinding?,
        rule: CompanionScheduleRule, timeZoneID: String, status: String, observedAt: Date,
    ) {
        self.id = id
        self.revision = revision
        self.authorityID = authorityID
        self.title = title
        self.instruction = instruction
        self.targetKind = targetKind
        self.targetProjectID = targetProjectID
        self.target = target
        self.rule = rule
        self.timeZoneID = timeZoneID
        self.status = status
        self.observedAt = observedAt
    }
}

public struct CompanionScheduleRule: Codable, Equatable, Sendable {
    public let kind: String
    public var instant: Date?
    public var seconds: Int?
    public var hour: Int?
    public var minute: Int?
    public var weekdays: [Int]?
    public var day: Int?

    public init(kind: String) {
        self.kind = kind
    }

    public var isValid: Bool {
        switch kind {
        case "once": instant.map(\.timeIntervalSince1970.isFinite) == true
        case "interval": seconds.map { $0 >= 60 } == true && instant.map(\.timeIntervalSince1970.isFinite) == true
        case "daily": validTime
        case "weekly": validTime && weekdays.map { !$0.isEmpty && $0.allSatisfy { (1 ... 7).contains($0) } } == true
        case "monthly": validTime && day.map { (1 ... 31).contains($0) } == true
        default: false
        }
    }

    private var validTime: Bool {
        hour.map { (0 ... 23).contains($0) } == true && minute.map { (0 ... 59).contains($0) } == true
    }
}

public struct CompanionScheduleRunSnapshot: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let scheduleRevision: Int
    public let status: String
    public let scheduledAt: Date
    public var requestID: UUID?
    public var intentID: String?
    public var receiptID: String?
    public var waitReason: String?
    public var workPackageIDs: [String]?
    /// Original launch contract and receipt facts; neither is a native goal result.
    public var requiresOwnGoal: Bool?
    public var requestedGoal: String?
    public var requestedGoalDigest: String?
    public var launchPhase: String?
    public var launchStartedAt: Date?
    public var launchedSession: CompanionSessionBinding?
    public var observedGoalID: String?
    public var observedGoalCreatedAt: Date?

    public init(id: String, scheduleRevision: Int, status: String, scheduledAt: Date) {
        self.id = id
        self.scheduleRevision = scheduleRevision
        self.status = status
        self.scheduledAt = scheduledAt
    }
}

/// Only edits an existing revision. The host retains its target, execution, policy and original authority.
public struct CompanionScheduleMutation: Codable, Equatable, Sendable {
    public let scheduleID: UUID
    public let expectedRevision: Int
    public let authorityID: UUID
    public let operation: String
    public var title: String?
    public var instruction: String?
    public var rule: CompanionScheduleRule?

    public init(scheduleID: UUID, expectedRevision: Int, authorityID: UUID, operation: String) {
        self.scheduleID = scheduleID
        self.expectedRevision = expectedRevision
        self.authorityID = authorityID
        self.operation = operation
    }

    public var isValid: Bool {
        guard expectedRevision >= 0,
              ["pause", "resume", "runNow", "skipNext", "archive", "restore", "edit"].contains(operation)
        else { return false }
        if operation != "edit" {
            return title == nil && instruction == nil && rule == nil
        }
        return (rule == nil || rule?.isValid == true)
            && title.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 200 } == true
            && instruction
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 16000 } == true
    }
}
