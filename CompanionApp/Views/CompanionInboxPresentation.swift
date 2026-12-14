import CompanionAPI
import Foundation

/// Read-only event presentation. Current session labels never replace historical event content.
struct CompanionInboxPresentation {
    let event: CompanionInboxEvent
    let project: String?
    let sessionTitle: String?
    let headline: String
    let contentUnavailable: Bool

    init(
        event: CompanionInboxEvent,
        session: CompanionSessionSnapshot? = nil,
        question: CompanionQuestion? = nil,
    ) {
        self.event = event
        let source = session.flatMap { $0.sessionID == event.sessionID ? $0 : nil }
        let currentQuestion = Self.matches(question, event: event) ? question : nil
        project = Self.nonempty(source?.project) ?? Self.nonempty(currentQuestion?.project)
        sessionTitle = Self.nonempty(source?.title)
        let original = Self.nonempty(event.title)
        let legacyCodes = ["companion.inbox.question", "companion.inbox.instruction"]
        let concreteTitle = original.flatMap { legacyCodes.contains($0) ? nil : $0 }
        let exactQuestion = Self.nonempty(currentQuestion?.text)
        headline = exactQuestion ?? concreteTitle ?? "Anlass wurde nicht übertragen"
        contentUnavailable = exactQuestion == nil && concreteTitle == nil
    }

    var isOpenQuestion: Bool {
        event.eventKind == "question" && event.status.lowercased() == "waiting"
    }

    var statusLabel: String {
        switch event.status.lowercased() {
        case "waiting": isOpenQuestion ? "Antwort ausstehend" : "Wartet"
        case "working": "In Arbeit"
        case "failed": "Fehlgeschlagen"
        case "unknown": "Ausgang unklar"
        case "resolved", "completed": "Erledigt"
        case "verified": "Geprüft"
        case "superseded": "Ersetzt"
        case "informational": "Hinweis"
        default: "Status: \(event.status)"
        }
    }

    var nextAction: String {
        switch event.status.lowercased() {
        case "waiting" where isOpenQuestion: "Du: Frage in der Quelle prüfen"
        case "waiting": "Wartegrund in der Quelle prüfen"
        case "failed": "Fehler in der Quelle prüfen"
        case "unknown": "Ausgang in der Quelle klären"
        case "working": "Bearbeitung läuft laut letztem Stand"
        case "superseded": "Aktuellen Verlauf in der Quelle lesen"
        case "resolved", "completed", "verified": "Ergebnis in der Quelle lesen"
        default: "Mitteilung lesen"
        }
    }

    var sourceLabel: String {
        let label = Self.nonempty(event.sourceLabel)
        if label == "companion.inbox.source.phone-to-mac" {
            return "iPhone → Mac"
        }
        return label ?? "Quelle nicht übertragen"
    }

    /// Visibility and read marks are dispositions, never evidence that a question was answered.
    func dispositionLabel(at now: Date) -> String {
        var labels: [String] = []
        switch event.visibility {
        case "normal": break
        case "ignored": labels.append("Ignoriert")
        case "archived": labels.append("Archiviert")
        default: labels.append("Sichtbarkeit: \(event.visibility)")
        }
        if let until = event.snoozedUntil, until > now {
            labels.append("Zurückgestellt")
        }
        labels.append(event.readAt == nil ? "Ungelesen" : "Gelesen")
        return labels.joined(separator: " · ")
    }

    /// Questions, failures, other waiting work, unclear outcomes, running work, then information.
    var priority: Int {
        if isOpenQuestion {
            return 0
        }
        return switch event.status.lowercased() {
        case "failed": 1
        case "waiting": 2
        case "unknown": 3
        case "working": 4
        default: 5
        }
    }

    func matches(search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [project, sessionTitle, headline, sourceLabel, statusLabel]
            .compactMap(\.self).contains { $0.localizedStandardContains(query) }
    }

    static func matches(_ question: CompanionQuestion?, event: CompanionInboxEvent) -> Bool {
        guard event.eventKind == "question", event.status.lowercased() == "waiting",
              let question, question.sessionID == event.sessionID else { return false }
        // An explicit event identity wins over a fingerprint, including when the two disagree.
        if let eventID = question.inboxEventID {
            return eventID == event.eventID
        }
        return event.questionFingerprint == CompanionQuestion.stableID(for: question.questionID)
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}
