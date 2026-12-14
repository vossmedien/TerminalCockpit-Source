import AutomationDomain
import Foundation

extension InboxQuery.Filter {
    var title: String {
        switch self {
        case .decisions: String(localized: "Entscheidungen", bundle: .main)
        case .attention: String(localized: "Aufmerksamkeit", bundle: .main)
        case .unread: String(localized: "Ungelesen", bundle: .main)
        case .all: String(localized: "Alle", bundle: .main)
        case .ignored: String(localized: "Ignoriert", bundle: .main)
        case .snoozed: String(localized: "Zurückgestellt", bundle: .main)
        case .resolved: String(localized: "Erledigt", bundle: .main)
        case .archived: String(localized: "Archiviert", bundle: .main)
        }
    }
}

extension InboxEvent.Kind {
    var symbol: String {
        switch self {
        case .question, .decision: "questionmark.circle"
        case .result: "checkmark.circle"
        case .schedule: "calendar.badge.clock"
        case .mail: "envelope"
        case .recovery: "arrow.clockwise"
        case .failure: "exclamationmark.triangle"
        case .summary: "text.alignleft"
        }
    }
}

extension InboxEvent.Status {
    var title: String {
        switch self {
        case .informational: String(localized: "Hinweis", bundle: .main)
        case .waiting: String(localized: "Wartet auf Entscheidung", bundle: .main)
        case .working: String(localized: "In Arbeit", bundle: .main)
        case .resolved: String(localized: "Erledigt", bundle: .main)
        case .superseded: String(localized: "Ersetzt", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .unknown: String(localized: "Ausgang noch unklar", bundle: .main)
        }
    }
}
