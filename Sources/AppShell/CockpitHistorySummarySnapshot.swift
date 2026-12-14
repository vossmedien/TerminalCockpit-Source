import CodexAPI
import Foundation

/// A captured multi-source slice. Only Root's checked native readers construct the input sources.
struct CockpitHistorySummarySnapshot: Sendable {
    enum Availability: String, Codable, Sendable {
        case captured, noReadableHistory, unavailable, bindingChanged
    }

    struct CapturedSource: Codable, Sendable {
        let source: CockpitSessionHistoryItem.Source
        let capturedAt: Date
        var availability: Availability
        var messages: [CodexVisibleMessage]
        let scope: String
        var omittedMessagesAtLeast = 0
        var omittedCharactersAtLeast = 0
        var excludedByBudget = false
    }

    static let maximumCharacters = 48000
    static let maximumMessages = 100
    let captureStartedAt: Date
    let captureFinishedAt: Date
    let sources: [CapturedSource]

    var messageCount: Int {
        sources.reduce(0) { $0 + $1.messages.count }
    }

    var contributingSourceCount: Int {
        sources.filter { !$0.messages.isEmpty }.count
    }

    init(sources: [CapturedSource], captureStartedAt: Date, captureFinishedAt: Date) throws {
        guard captureFinishedAt >= captureStartedAt,
              Set(sources.map(\.source.sessionID)).count == sources.count else {
            throw CockpitHistorySummaryError.invalidCapture
        }
        self.captureStartedAt = captureStartedAt
        self.captureFinishedAt = captureFinishedAt
        let eligible = sources.filter(Self.isEligible)
        let recipients = min(Self.maximumMessages, eligible.count)
        var index = 0
        self.sources = sources.map { original in
            var source = original
            source.omittedMessagesAtLeast = max(0, source.omittedMessagesAtLeast)
            source.omittedCharactersAtLeast = max(0, source.omittedCharactersAtLeast)
            guard Self.isEligible(source) else {
                if source.availability == .captured {
                    source.availability = source.source.binding == nil ? .unavailable : .noReadableHistory
                }
                source.omittedMessagesAtLeast += source.messages.count
                source.omittedCharactersAtLeast += source.messages.reduce(0) { $0 + $1.text.count }
                source.messages = []
                return source
            }
            defer { index += 1 }
            let characters = index < recipients
                ? Self.maximumCharacters / recipients + (index < Self.maximumCharacters % recipients ? 1 : 0) : 0
            let messages = index < recipients
                ? Self.maximumMessages / recipients + (index < Self.maximumMessages % recipients ? 1 : 0) : 0
            let selected = Self.bounded(source.messages, count: messages, characters: characters)
            source.excludedByBudget = selected.isEmpty
            source.omittedMessagesAtLeast += source.messages.count - selected.count
            source.omittedCharactersAtLeast += source.messages.reduce(0) { $0 + $1.text.count }
                - selected.reduce(0) { $0 + $1.text.count }
            source.messages = selected
            return source
        }
    }

    func matches(_ requested: [CockpitSessionHistoryItem.Source]) -> Bool {
        Set(sources.map(\.source.referenceKey)) == Set(requested.map(\.referenceKey))
            && requested.count == sources.count
    }

    private static func isEligible(_ source: CapturedSource) -> Bool {
        source.source.binding != nil && source.availability == .captured
            && source.messages.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func bounded(
        _ messages: [CodexVisibleMessage], count: Int, characters: Int,
    ) -> [CodexVisibleMessage] {
        var remaining = characters
        var selected: [CodexVisibleMessage] = []
        let visible = messages.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for message in visible.suffix(count).reversed() where remaining > 0 {
            let text = String(message.text.suffix(remaining))
            selected.append(.init(role: message.role, text: text, id: message.id))
            remaining -= text.count
        }
        return Array(selected.reversed())
    }
}

enum CockpitHistorySummaryError: Error, LocalizedError {
    case invalidCapture, noHistory, alreadyRunning, invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidCapture: "Die erfassten Quellbindungen passen nicht mehr zur Auswahl. Bitte neu erfassen."
        case .noHistory: "Für diese Auswahl ist noch kein lesbarer Verlauf verfügbar."
        case .alreadyRunning: "Die vorherige Generierung läuft noch oder wird gerade beendet."
        case .invalidResponse: "Das Modell hat keine lesbare Zusammenfassung geliefert."
        }
    }
}
