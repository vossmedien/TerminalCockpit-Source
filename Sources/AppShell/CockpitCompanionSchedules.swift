import AutomationDomain
import CompanionAPI
import CoreDomain
import Foundation

/// Maps the existing scheduler cache. Root owns freshness, publication and effect-time authorization.
enum CockpitCompanionSchedules {
    static func snapshot(
        _ action: ScheduledAction, runs: [ScheduledRun]?,
        bindings: [UUID: CompanionSessionBinding], observedAt: Date,
    ) -> CompanionScheduleSnapshot {
        let target = targetIdentity(action.target)
        let binding = target.session.flatMap { session in
            bindings[session.sessionID.rawValue].flatMap {
                $0.projectID == session.projectID.rawValue && $0.accountID == session.accountID.rawValue
                    && $0.threadID == session.threadID ? $0 : nil
            }
        }
        var result = CompanionScheduleSnapshot(
            id: action.id, revision: action.revision, authorityID: action.authority.requestID,
            title: action.title, instruction: action.instruction, targetKind: target.kind,
            targetProjectID: target.projectID, target: binding, rule: rule(action.rule),
            timeZoneID: action.timeZoneID, status: action.status.rawValue, observedAt: observedAt,
        )
        result.source = "SchedulingController cache"
        result.targetSessionID = target.session?.sessionID.rawValue
        result.targetAccountID = target.session?.accountID.rawValue
        result.targetThreadID = target.session?.threadID
        result.targetProvider = target.session?.provider
        result.nextRunAt = action.nextRunAt
        result.runs = runs.map { $0.filter { $0.scheduleID == action.id }.map(run) }
        // A cached schedule is not permission to invoke the controller. Root advertises only guarded ports.
        result.supportedOperations = nil
        return result
    }

    private static func targetIdentity(
        _ target: ScheduledTarget,
    ) -> (kind: String, projectID: UUID?, session: ScheduledSessionTarget?) {
        switch target {
        case let .session(session): ("session", session.projectID.rawValue, session)
        case let .project(project): ("project", project.rawValue, nil)
        case let .orchestrator(project): ("orchestrator", project?.rawValue, nil)
        }
    }

    static func rule(_ rule: ScheduleRule) -> CompanionScheduleRule {
        var result: CompanionScheduleRule
        switch rule {
        case let .once(date):
            result = .init(kind: "once"); result.instant = date
        case let .interval(seconds, anchor):
            result = .init(kind: "interval"); result.seconds = seconds; result.instant = anchor
        case let .daily(hour, minute):
            result = .init(kind: "daily"); result.hour = hour; result.minute = minute
        case let .weekly(weekdays, hour, minute):
            result = .init(kind: "weekly"); result.weekdays = weekdays; result.hour = hour; result.minute = minute
        case let .monthly(day, hour, minute):
            result = .init(kind: "monthly"); result.day = day; result.hour = hour; result.minute = minute
        }
        return result
    }

    private static func run(_ native: ScheduledRun) -> CompanionScheduleRunSnapshot {
        var result = CompanionScheduleRunSnapshot(
            id: native.id, scheduleRevision: native.scheduleRevision,
            status: native.status.rawValue, scheduledAt: native.scheduledAt,
        )
        result.requestID = native.manualRequestID
        result.receiptID = native.receiptID
        result.waitReason = native.reason
        result.workPackageIDs = native.workPackageIDs.map(\.rawValue.uuidString)
        // Recurring runs have no manual request UUID; their stored string ID remains the authority.
        return result
    }
}
