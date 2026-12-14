import AutomationDomain
import Foundation

struct ScheduleDraft {
    enum Kind: String, CaseIterable {
        case once = "Einmalig"
        case interval = "Zeitintervall"
        case daily = "Täglich"
        case weekdays = "Werktage"
        case weekly = "Ausgewählte Wochentage"
        case monthly = "Monatlich"
    }

    var title = ""
    var instruction = ""
    var targetID = ""
    var kind = Kind.once
    var date = Date().addingTimeInterval(3600)
    var timeZoneID = "Europe/Berlin"
    var intervalMinutes = 60
    var weekdays: Set<Int> = [2, 3, 4, 5, 6]
    var monthDay = 1
    var missedPolicy = ScheduledAction.MissedPolicy.ask
    var hasEnd = false
    var end = Date().addingTimeInterval(30 * 86400)
    var hasMaximum = false
    var maximumRuns = 10
    var stopWhenVerified = false
    var deliveryMinutes = 5
    var execution = ScheduledExecutionChoice()
    var mailSelection: ScheduledMailSelection?

    init(action: ScheduledAction?, targets: [ScheduledTargetOption], preferredTarget: ScheduledTarget?) {
        targetID = targets.first(where: { $0.target == preferredTarget })?.id ?? targets.first?.id ?? ""
        guard let action else { return }
        title = action.title
        instruction = action.instruction
        targetID = targets.first(where: { $0.target == action.target })?.id ?? ""
        timeZoneID = action.timeZoneID
        missedPolicy = action.missedPolicy
        hasEnd = action.endsAt != nil
        end = action.endsAt ?? end
        hasMaximum = action.maximumRuns != nil
        maximumRuns = action.maximumRuns ?? 10
        stopWhenVerified = action.stopWhenVerified
        deliveryMinutes = max(1, action.deliveryWindowSeconds / 60)
        execution = action.execution
        mailSelection = action.mailSelection
        readRule(action.rule)
    }

    var rule: ScheduleRule {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? .gmt
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        switch kind {
        case .once: return .once(date)
        case .interval: return .interval(seconds: intervalMinutes * 60, anchor: date)
        case .daily: return .daily(hour: hour, minute: minute)
        case .weekdays: return .weekly(weekdays: [2, 3, 4, 5, 6], hour: hour, minute: minute)
        case .weekly: return .weekly(weekdays: weekdays.sorted(), hour: hour, minute: minute)
        case .monthly: return .monthly(day: monthDay, hour: hour, minute: minute)
        }
    }

    func action(initial: ScheduledAction?, targets: [ScheduledTargetOption]) throws -> ScheduledAction {
        guard let target = targets.first(where: { $0.id == targetID })?.target else {
            throw AutomationStoreError.invalidInput("Bitte ein vorhandenes Ziel auswählen.")
        }
        let now = Date()
        var action = ScheduledAction(
            id: initial?.id ?? UUID(), revision: initial?.revision ?? 0, title: title, instruction: instruction,
            target: target, execution: execution, rule: rule,
            sessionContext: initial?.target == target ? initial?.sessionContext : nil,
            mailSelection: mailSelection, timeZoneID: timeZoneID,
            status: initial?.status ?? .active, missedPolicy: missedPolicy,
            startsAt: initial?.startsAt ?? now, endsAt: hasEnd ? end : nil,
            maximumRuns: hasMaximum ? maximumRuns : nil, stopWhenVerified: stopWhenVerified,
            deliveryWindowSeconds: deliveryMinutes * 60, claimedRunCount: initial?.claimedRunCount ?? 0,
            authority: .init(origin: .editor, instruction: instruction), createdAt: initial?.createdAt ?? now,
        )
        if let request = initial?.mailWorkRequest {
            action.mailWorkRequest = MailWorkRequest(
                requestID: request.requestID, projectID: request.projectID, message: request.message,
                instruction: instruction, writeBoundaries: request.writeBoundaries,
                acceptanceCriteria: request.acceptanceCriteria,
            )
        }
        try action.validate()
        action.nextRunAt = try action.next(after: now.addingTimeInterval(-0.001))
        guard action.nextRunAt != nil || initial != nil else {
            throw AutomationStoreError.invalidInput("Für diesen Plan liegt kein Termin in der Zukunft.")
        }
        return action
    }

    private mutating func readRule(_ rule: ScheduleRule) {
        switch rule {
        case let .once(instant): kind = .once; date = instant
        case let .interval(seconds, anchor): kind = .interval; intervalMinutes = seconds / 60; date = anchor
        case let .daily(hour, minute): kind = .daily; setTime(hour, minute)
        case let .weekly(days, hour, minute):
            kind = Set(days) == Set([2, 3, 4, 5, 6]) ? .weekdays : .weekly
            weekdays = Set(days)
            setTime(hour, minute)
        case let .monthly(day, hour, minute): kind = .monthly; monthDay = day; setTime(hour, minute)
        }
    }

    private mutating func setTime(_ hour: Int, _ minute: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? .gmt
        date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? date
    }
}
