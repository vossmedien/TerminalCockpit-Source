import AutomationDomain
import CoreDomain
import Foundation

/// Public v1 input only. Stored IDs, counters, authority and next occurrence are never client-writable.
public struct SchedulingAgentDefinition: Decodable, Sendable {
    let title: String
    let instruction: String
    private let target: Target
    private let rule: Rule
    let timeZone: String
    let startsAt: Date?
    let endsAt: Date?
    let maximumRuns: Int?
    let stopWhenVerified: Bool?
    let missedPolicy: ScheduledAction.MissedPolicy?
    let deliveryWindowSeconds: Int?
    let enabled: Bool?
    private let execution: Execution?
    private let hasEndsAt: Bool
    private let hasMaximumRuns: Bool

    enum CodingKeys: String, CodingKey {
        case title, instruction, target, rule, enabled, execution
        case timeZone = "time_zone", startsAt = "starts_at", endsAt = "ends_at", maximumRuns = "maximum_runs"
        case stopWhenVerified = "stop_when_verified", missedPolicy = "missed_policy"
        case deliveryWindowSeconds = "delivery_window_seconds"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        title = try fields.decode(String.self, forKey: .title)
        instruction = try fields.decode(String.self, forKey: .instruction)
        target = try fields.decode(Target.self, forKey: .target)
        rule = try fields.decode(Rule.self, forKey: .rule)
        timeZone = try fields.decode(String.self, forKey: .timeZone)
        startsAt = try fields.decodeIfPresent(Date.self, forKey: .startsAt)
        endsAt = try fields.decodeIfPresent(Date.self, forKey: .endsAt)
        maximumRuns = try fields.decodeIfPresent(Int.self, forKey: .maximumRuns)
        stopWhenVerified = try fields.decodeIfPresent(Bool.self, forKey: .stopWhenVerified)
        missedPolicy = try fields.decodeIfPresent(ScheduledAction.MissedPolicy.self, forKey: .missedPolicy)
        deliveryWindowSeconds = try fields.decodeIfPresent(Int.self, forKey: .deliveryWindowSeconds)
        enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled)
        execution = try fields.decodeIfPresent(Execution.self, forKey: .execution)
        hasEndsAt = fields.contains(.endsAt)
        hasMaximumRuns = fields.contains(.maximumRuns)
    }

    /// The native consumer still validates the original caller, target, Goal, STOP and reserve.
    public func action(requestID: UUID, replacing original: ScheduledAction? = nil, now: Date = Date()) throws
        -> ScheduledAction {
        let (nativeTarget, context) = try target.native()
        let action = try ScheduledAction(
            id: original?.id ?? requestID, revision: original?.revision ?? 0,
            title: title, instruction: instruction, target: nativeTarget,
            execution: execution?.native ?? original?.execution ?? .init(), rule: rule.native(),
            sessionContext: context, mailSelection: original?.mailSelection, mailWorkRequest: original?.mailWorkRequest,
            timeZoneID: timeZone, status: enabled.map { $0 ? .active : .paused } ?? original?.status ?? .active,
            missedPolicy: missedPolicy ?? original?.missedPolicy ?? .ask,
            startsAt: startsAt ?? original?.startsAt ?? now, endsAt: hasEndsAt ? endsAt : original?.endsAt,
            maximumRuns: hasMaximumRuns ? maximumRuns : original?.maximumRuns,
            stopWhenVerified: stopWhenVerified ?? original?.stopWhenVerified ?? false,
            deliveryWindowSeconds: deliveryWindowSeconds ?? original?.deliveryWindowSeconds ?? 300,
            claimedRunCount: original?.claimedRunCount ?? 0,
            authority: .init(requestID: requestID, origin: .directChat, instruction: instruction, createdAt: now),
            createdAt: original?.createdAt ?? now, updatedAt: now,
        )
        try action.validate()
        return action
    }

    public static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { input in
            let value = try input.singleValueContainer().decode(String.self)
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = format.date(from: value) {
                return date
            }
            format.formatOptions = [.withInternetDateTime]
            guard let date = format.date(from: value) else {
                throw AutomationStoreError.invalidInput("Ein absoluter ISO-8601-Zeitpunkt wird benötigt.")
            }
            return date
        }
        return try decoder.decode(Self.self, from: data)
    }
}

private extension SchedulingAgentDefinition {
    struct Execution: Decodable, Sendable {
        let accountID: UUID?
        let provider: String?
        let model: String?
        let reasoningEffort: String?

        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", provider, model, reasoningEffort = "reasoning_effort"
        }

        var native: ScheduledExecutionChoice {
            .init(
                accountID: accountID.map { .init(rawValue: $0) },
                provider: provider,
                model: model,
                reasoningEffort: reasoningEffort,
            )
        }
    }

    struct Rule: Decodable, Sendable {
        let kind: String
        let instant: Date?
        let seconds: Int?
        let hour: Int?
        let minute: Int?
        let weekdays: [Int]?
        let day: Int?

        func native() throws -> ScheduleRule {
            switch kind {
            case "once": if let instant {
                    return .once(instant)
                }
            case "interval": if let seconds, let instant {
                    return .interval(seconds: seconds, anchor: instant)
                }
            default: return try clockRule()
            }
            throw AutomationStoreError.invalidInput("Die Zeitplanregel ist unvollständig oder unbekannt.")
        }

        private func clockRule() throws -> ScheduleRule {
            guard let hour, let minute else { throw AutomationStoreError.invalidInput("Die Uhrzeit fehlt.") }
            switch kind {
            case "daily": return .daily(hour: hour, minute: minute)
            case "weekly": if let weekdays {
                    return .weekly(weekdays: weekdays, hour: hour, minute: minute)
                }
            case "monthly": if let day {
                    return .monthly(day: day, hour: hour, minute: minute)
                }
            default: break
            }
            throw AutomationStoreError.invalidInput("Die Kalenderregel ist unvollständig oder unbekannt.")
        }
    }

    struct Target: Decodable, Sendable {
        let kind: String
        let projectID: UUID?
        let sessionID: UUID?
        let accountID: UUID?
        let provider: String?
        let threadID: String?
        let originalCWD: String?
        let goalCreatedAt: Int64?
        let goalObjectiveSHA256: String?
        let goalTokenBudget: Int64?

        enum CodingKeys: String, CodingKey {
            case kind, projectID = "project_id", sessionID = "session_id", accountID = "account_id", provider
            case threadID = "thread_id", originalCWD = "original_cwd", goalCreatedAt = "goal_created_at"
            case goalObjectiveSHA256 = "goal_objective_sha256"
            case goalTokenBudget = "goal_token_budget"
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = try fields.decode(String.self, forKey: .kind)
            projectID = try fields.decodeIfPresent(UUID.self, forKey: .projectID)
            sessionID = try fields.decodeIfPresent(UUID.self, forKey: .sessionID)
            accountID = try fields.decodeIfPresent(UUID.self, forKey: .accountID)
            provider = try fields.decodeIfPresent(String.self, forKey: .provider)
            threadID = try fields.decodeIfPresent(String.self, forKey: .threadID)
            originalCWD = try fields.decodeIfPresent(String.self, forKey: .originalCWD)
            goalCreatedAt = try fields.decodeIfPresent(Int64.self, forKey: .goalCreatedAt)
            goalObjectiveSHA256 = try fields.decodeIfPresent(String.self, forKey: .goalObjectiveSHA256)
            goalTokenBudget = try fields.decodeIfPresent(Int64.self, forKey: .goalTokenBudget)
            if kind == "session" {
                guard fields.contains(.goalCreatedAt), fields.contains(.goalObjectiveSHA256),
                      fields.contains(.goalTokenBudget) else {
                    throw AutomationStoreError.invalidInput("Die ursprüngliche Goalbeobachtung fehlt.")
                }
            }
        }

        func native() throws -> (ScheduledTarget, ScheduledSessionContext?) {
            switch kind {
            case "project": if let projectID {
                    return (.project(.init(rawValue: projectID)), nil)
                }
            case "orchestrator": return (.orchestrator(projectID: projectID.map { .init(rawValue: $0) }), nil)
            case "session":
                if let projectID, let sessionID, let accountID, let provider, let threadID, let originalCWD {
                    let target = ScheduledSessionTarget(
                        sessionID: .init(rawValue: sessionID), projectID: .init(rawValue: projectID),
                        accountID: .init(rawValue: accountID), provider: provider, threadID: threadID,
                    )
                    let context = ScheduledSessionContext(
                        target: target, workingDirectory: originalCWD, goalCreatedAt: goalCreatedAt,
                        goalObjectiveSHA256: goalObjectiveSHA256, goalTokenBudget: goalTokenBudget,
                    )
                    try context.validate()
                    return (.session(target), context)
                }
            default: break
            }
            throw AutomationStoreError.invalidInput("Die ursprüngliche Zielbindung fehlt.")
        }
    }
}
