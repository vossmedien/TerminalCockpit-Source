import AutomationDomain
import Foundation

/// Presentation only. Neither text nor age grants permission to act on a source.
struct InboxMessageContent: Equatable, Sendable {
    let headline: String
    let status: String
    let nextStep: String
    let priority: Int

    init(event: InboxEvent) {
        let excerpt = Self.excerpt(event.body)
        let title = Self.excerpt(event.title)
        headline = excerpt.isEmpty ? (title.isEmpty ? "Inhalt nicht verfügbar" : title) : excerpt
        status = Self.status(event)
        nextStep = Self.nextStep(event)
        priority = switch event.status {
        case .failed: 0
        case .waiting: 1
        case .unknown: 2
        case .working: 3
        case .informational: 4
        case .resolved: 5
        case .superseded: 6
        }
    }

    private static func excerpt(_ text: String) -> String {
        // Bound work even when a source supplies an unexpectedly large body. Full text stays in details.
        let words = text.prefix(1024).split(whereSeparator: \.isWhitespace)
        let normalized = words.joined(separator: " ")
        return normalized.count > 220 ? String(normalized.prefix(219)) + "…" : normalized
    }

    private static func status(_ event: InboxEvent) -> String {
        guard event.status == .waiting else { return event.status.title }
        return switch event.kind {
        case .question: "Rückfrage offen"
        case .decision: "Entscheidung offen"
        default: "Wartet / blockiert"
        }
    }

    private static func nextStep(_ event: InboxEvent) -> String {
        switch event.status {
        case .waiting:
            switch event.kind {
            case .question: "Du · Rückfrage in der Originalsession prüfen"
            case .decision: "Zuständige Stelle · Entscheidung in der Quelle prüfen"
            default: "Zuständige Session · Wartegrund in der Quelle klären"
            }
        case .failed: "Zuständige Session · Fehler in der Quelle prüfen"
        case .unknown: "Zuständige Session · Ausgang prüfen; nicht blind erneut senden"
        case .working: "Ausführung verfolgen · Ergebnis noch offen"
        case .resolved: "Ergebnis ansehen · für diese Meldung ist keine Antwort offen"
        case .superseded: "Überholt · aktuellen Kontext in der Quelle prüfen"
        case .informational: "Zur Kenntnis · bei Bedarf Quelle öffnen"
        }
    }
}
