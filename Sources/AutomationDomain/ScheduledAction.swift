import CryptoKit
import Foundation

public struct ScheduledAction: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, CaseIterable, Sendable {
        case active, paused, completed, archived
    }

    public enum MissedPolicy: String, Codable, CaseIterable, Sendable {
        case skip, latestOnce, ask
    }

    public let id: UUID
    public var revision: Int
    public var title: String
    public var instruction: String
    public var mailSelection: ScheduledMailSelection?
    /// Retains the exact source and user-supplied work boundaries of a prepared mail request.
    public var mailWorkRequest: MailWorkRequest?
    public var target: ScheduledTarget
    /// A captured native session context; nil retains the legacy desktop plan contract.
    public var sessionContext: ScheduledSessionContext?
    public var execution: ScheduledExecutionChoice
    public var rule: ScheduleRule
    public var timeZoneID: String
    public var status: Status
    public var missedPolicy: MissedPolicy
    public var startsAt: Date
    public var endsAt: Date?
    public var maximumRuns: Int?
    public var stopWhenVerified: Bool
    public var deliveryWindowSeconds: Int
    public var nextRunAt: Date?
    public var claimedRunCount: Int
    public private(set) var authority: ScheduledAuthority
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(), revision: Int = 0, title: String, instruction: String,
        target: ScheduledTarget, execution: ScheduledExecutionChoice = .init(), rule: ScheduleRule,
        sessionContext: ScheduledSessionContext? = nil,
        mailSelection: ScheduledMailSelection? = nil, mailWorkRequest: MailWorkRequest? = nil,
        timeZoneID: String = "Europe/Berlin", status: Status = .active, missedPolicy: MissedPolicy = .ask,
        startsAt: Date = Date(), endsAt: Date? = nil, maximumRuns: Int? = nil,
        stopWhenVerified: Bool = false, deliveryWindowSeconds: Int = 300, nextRunAt: Date? = nil,
        claimedRunCount: Int = 0, authority: ScheduledAuthority, createdAt: Date = Date(), updatedAt: Date? = nil,
    ) {
        self.id = id
        self.revision = revision
        self.title = title
        self.instruction = instruction
        self.mailSelection = mailSelection
        self.mailWorkRequest = mailWorkRequest
        self.target = target
        self.sessionContext = sessionContext
        self.execution = execution
        self.rule = rule
        self.timeZoneID = timeZoneID
        self.status = status
        self.missedPolicy = missedPolicy
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.maximumRuns = maximumRuns
        self.stopWhenVerified = stopWhenVerified
        self.deliveryWindowSeconds = deliveryWindowSeconds
        self.nextRunAt = nextRunAt
        self.claimedRunCount = claimedRunCount
        self.authority = authority
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        if authority.contentDigest == nil {
            self.authority = .init(
                requestID: authority.requestID, origin: authority.origin, instruction: authority.instruction,
                createdAt: authority.createdAt, contentDigest: contentDigest(),
            )
        }
    }

    public func validate() throws {
        try rule.validate(timeZoneID: timeZoneID)
        if let context = sessionContext {
            try context.validate()
            guard target == .session(context.target) else { throw AutomationStoreError.identityConflict }
        }
        if let request = mailWorkRequest {
            try request.validate()
            guard target == .project(request.projectID), instruction == request.instruction,
                  mailSelection == .message(request.message.reference) else {
                throw AutomationStoreError.invalidInput("Mailquelle, Projekt und Nutzerauftrag passen nicht zusammen.")
            }
        }
        guard revision >= 0, claimedRunCount >= 0, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 200, !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              instruction.count <= 16000, deliveryWindowSeconds >= 0,
              authority.instruction.count <= 16000, !authority.instruction.isEmpty,
              maximumRuns.map({ $0 > 0 }) ?? true,
              endsAt.map({ $0 > startsAt }) ?? true
        else { throw AutomationStoreError.invalidInput("Der geplante Auftrag ist unvollständig oder ungültig.") }
        for date in [startsAt, endsAt, nextRunAt, createdAt, updatedAt, authority.createdAt].compactMap(\.self) {
            guard date.timeIntervalSince1970.isFinite, abs(date.timeIntervalSince1970) < 253_402_300_800 else {
                throw AutomationStoreError.invalidInput("Ein Datum liegt außerhalb des gültigen Bereichs.")
            }
        }
    }

    public func next(after date: Date) throws -> Date? {
        guard maximumRuns.map({ claimedRunCount < $0 }) ?? true else { return nil }
        let lower = max(date, startsAt.addingTimeInterval(-0.001))
        guard let next = try rule.next(after: lower, timeZoneID: timeZoneID),
              endsAt.map({ next <= $0 }) ?? true else { return nil }
        return next
    }

    /// Changing the work or destination cannot retain a previous request's execution authority.
    public func reauthorizing(requestID: UUID, at date: Date = Date()) -> Self {
        var changed = self
        changed.authority = .init(
            requestID: requestID, origin: authority.origin, instruction: instruction, createdAt: date,
            contentDigest: changed.contentDigest(),
        )
        return changed
    }

    public func hasSameAuthorizedWork(as other: Self) -> Bool {
        target == other.target && sessionContext == other.sessionContext && instruction == other.instruction
            && execution == other.execution && mailSelection == other.mailSelection
            && mailWorkRequest == other.mailWorkRequest
    }

    /// Whether this occurrence still carries the consent for exactly this content. A content change
    /// after the grant is `changed` even when the request id and revision still look valid; a
    /// paused, archived or completed schedule is `disarmed` and never runs under old consent.
    public var authorityState: AuthorityState {
        if let digest = authority.contentDigest {
            guard digest == contentDigest() else { return .changed }
        } else if authority.instruction != instruction {
            return .changed
        }
        return status == .active ? .sharp : .disarmed
    }

    public enum AuthorityState: String, Codable, Equatable, Sendable {
        case sharp
        case changed
        case disarmed

        public var title: String {
            switch self {
            case .sharp: String(localized: "scharf", bundle: .main)
            case .changed: String(localized: "geändert", bundle: .main)
            case .disarmed: String(localized: "entschärft", bundle: .main)
            }
        }
    }

    /// Canonical digest of the agreed content. The authority record keeps only the hash, never a
    /// second copy of prompts or mail text.
    public func contentDigest() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let content = Content(
            title: title, instruction: instruction, target: target, sessionContext: sessionContext,
            execution: execution, rule: rule, timeZoneID: timeZoneID, missedPolicy: missedPolicy,
            startsAt: startsAt, endsAt: endsAt, maximumRuns: maximumRuns,
            stopWhenVerified: stopWhenVerified, deliveryWindowSeconds: deliveryWindowSeconds,
            mailSelection: mailSelection, mailWorkRequest: mailWorkRequest,
        )
        let data = (try? encoder.encode(content)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct Content: Encodable {
        let title: String
        let instruction: String
        let target: ScheduledTarget
        let sessionContext: ScheduledSessionContext?
        let execution: ScheduledExecutionChoice
        let rule: ScheduleRule
        let timeZoneID: String
        let missedPolicy: MissedPolicy
        let startsAt: Date
        let endsAt: Date?
        let maximumRuns: Int?
        let stopWhenVerified: Bool
        let deliveryWindowSeconds: Int
        let mailSelection: ScheduledMailSelection?
        let mailWorkRequest: MailWorkRequest?
    }
}

/// No Goal means an observed absence, not permission to adopt a Goal created later.
public struct ScheduledSessionContext: Codable, Equatable, Sendable {
    public let target: ScheduledSessionTarget
    public let workingDirectory: String
    public let goalCreatedAt: Int64?
    public let goalObjectiveSHA256: String?
    public let goalTokenBudget: Int64?

    public init(
        target: ScheduledSessionTarget, workingDirectory: String,
        goalCreatedAt: Int64?, goalObjectiveSHA256: String?, goalTokenBudget: Int64? = nil,
    ) {
        self.target = target
        self.workingDirectory = workingDirectory
        self.goalCreatedAt = goalCreatedAt
        self.goalObjectiveSHA256 = goalObjectiveSHA256
        self.goalTokenBudget = goalTokenBudget
    }

    public func validate() throws {
        guard workingDirectory.hasPrefix("/"), workingDirectory.utf8.count <= 4096,
              !workingDirectory.contains(where: { $0.isNewline || $0 == "\0" }),
              target.threadID.map({ !$0.isEmpty && $0.utf8.count <= 1024 }) == true,
              target.provider == "claude" ? goalCreatedAt == nil
              : (goalCreatedAt == nil) == (goalObjectiveSHA256 == nil),
              goalTokenBudget.map({ $0 > 0 && goalObjectiveSHA256 != nil }) ?? true,
              goalCreatedAt.map({ $0 > 0 }) ?? true,
              goalObjectiveSHA256.map({
                  $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) }
              }) ?? true else { throw AutomationStoreError.invalidInput("Ungültige originale Session-/Goalbindung.") }
    }
}
