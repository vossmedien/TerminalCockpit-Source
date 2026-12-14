import AutomationDomain
import Foundation
import MailboxFeature
import SchedulingFeature

actor CockpitScheduledMailResolver: ScheduledMailResolving {
    let sources: MailboxSourceRegistry

    init(sources: MailboxSourceRegistry) {
        self.sources = sources
    }

    func resolve(_ selection: ScheduledMailSelection) async throws -> MailMessageSnapshot {
        switch selection {
        case let .message(reference):
            return try await sources.message(sourceID: reference.sourceID, reference: reference)
        case let .latest(sourceID, query):
            guard query.accountID != nil || query.mailboxID != nil else {
                throw AutomationStoreError
                    .invalidInput("Für die neueste Mail bitte Konto oder Postfach eindeutig festlegen.")
            }
            let result = try await sources.searchResult(sourceID: sourceID, query: query)
            let newest = try latestMessage(in: result, sourceID: sourceID, query: query)
            return try await sources.message(sourceID: sourceID, reference: newest.reference)
        }
    }

    private func latestMessage(
        in result: MailSearchResult, sourceID: MailSourceID, query: MailQuery,
    ) throws -> MailMessageSnapshot {
        guard result.completeness == .complete, result.coverageIssues.isEmpty else {
            throw AutomationStoreError.invalidInput(
                "Die Mailsuche ist unvollständig. Bitte eine konkrete Nachricht auswählen oder die Quelle prüfen.",
            )
        }
        guard !result.messages.isEmpty else {
            throw AutomationStoreError.invalidInput("Keine passende Mail gefunden.")
        }
        guard result.messages.allSatisfy({ message in
            message.reference.sourceID == sourceID
                && (query.accountID == nil || message.reference.accountID == query.accountID)
                && (query.mailboxID == nil || message.reference.mailboxID == query.mailboxID)
                && message.receivedAt?.timeIntervalSince1970.isFinite == true
        }) else {
            throw AutomationStoreError.invalidInput("Die Mailtreffer haben keine eindeutige Quelle oder Empfangszeit.")
        }
        let sorted = result.messages.sorted { ($0.receivedAt ?? .distantPast) > ($1.receivedAt ?? .distantPast) }
        guard let newest = sorted.first,
              sorted.dropFirst().first?.receivedAt != newest.receivedAt else {
            throw AutomationStoreError
                .invalidInput("Mehrere neueste Mails sind gleich datiert. Bitte gezielt auswählen.")
        }
        return newest
    }
}
