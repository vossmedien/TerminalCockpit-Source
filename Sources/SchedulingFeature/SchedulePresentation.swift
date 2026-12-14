import AutomationDomain
import DesignSystem
import Foundation

public struct ScheduledTargetOption: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let target: ScheduledTarget

    public init(id: String, title: String, target: ScheduledTarget) {
        self.id = id
        self.title = title
        self.target = target
    }
}

extension ScheduledAction.Status {
    var title: String {
        switch self {
        case .active: String(localized: "Aktiv", bundle: .main)
        case .paused: String(localized: "Pausiert", bundle: .main)
        case .completed: String(localized: "Abgeschlossen", bundle: .main)
        case .archived: String(localized: "Archiviert", bundle: .main)
        }
    }

    /// Active runs on its own (working), paused waits, completed is done; archived recedes.
    var signalRole: CockpitSignal.Role {
        switch self {
        case .active: .working
        case .paused: .neutral
        case .completed: .done
        case .archived: .muted
        }
    }
}

extension ScheduledAction.MissedPolicy {
    var title: String {
        switch self {
        case .skip: String(localized: "Überspringen", bundle: .main)
        case .latestOnce: String(localized: "Letzten Termin einmal nachholen", bundle: .main)
        case .ask: String(localized: "Als verpasst zur Entscheidung ablegen", bundle: .main)
        }
    }
}

extension ScheduledRun.Status {
    var title: String {
        switch self {
        case .claimed: String(localized: "Vorbereitet", bundle: .main)
        case .waiting: String(localized: "Wartet", bundle: .main)
        case .sending: String(localized: "Wird zugestellt", bundle: .main)
        case .queued: String(localized: "In Warteschlange", bundle: .main)
        case .accepted: String(localized: "Angenommen", bundle: .main)
        case .working: String(localized: "In Arbeit", bundle: .main)
        case .resultSubmitted: String(localized: "Ergebnis vorgelegt", bundle: .main)
        case .verified: String(localized: "Verifiziert", bundle: .main)
        case .missed: String(localized: "Verpasst", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .cancelled: String(localized: "Abgebrochen", bundle: .main)
        case .deliveryUnknown: String(localized: "Zustellung unklar", bundle: .main)
        }
    }
}

extension ScheduleRule {
    var title: String {
        switch self {
        case .once: String(localized: "Einmalig", bundle: .main)
        case let .interval(seconds, _): String(localized: "Alle \(seconds / 60) Minuten", bundle: .main)
        case let .daily(hour, minute): String(format: "Täglich %02d:%02d", hour, minute)
        case let .weekly(days, hour, minute):
            "\(weekdays(days)) "
                + String(format: "%02d:%02d", hour, minute)
        case let .monthly(day, hour, minute): String(format: "Monatlich am %d. um %02d:%02d", day, hour, minute)
        }
    }

    private func weekdays(_ days: [Int]) -> String {
        days.filter { (1 ... 7).contains($0) }.sorted()
            .map { Calendar.current.shortWeekdaySymbols[$0 - 1] }
            .joined(separator: ", ")
    }
}
