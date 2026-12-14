import AutomationDomain
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import InboxFeature

struct CockpitClaudeInboxSource: Equatable, Sendable {
    let sessionID: SessionID
    let accountID: AccountID
    let threadID: String
    let directory: URL
    let configuration: URL?
}

/// Reads only the original source of retained waiting dialogs; never opens or resumes a CLI.
struct CockpitClaudeInboxHistory: Sendable {
    static let shared = CockpitClaudeInboxHistory()
    private let results = ClaudeQuestionResultStore()

    func resolutions(
        for sources: [CockpitClaudeInboxSource], persistence: any InboxPersistence,
    ) async throws -> [CockpitInboxQuestionResolution] {
        guard !sources.isEmpty else { return [] }
        let waiting = try await waitingQuestions(of: sources, persistence: persistence)
        var result: [CockpitInboxQuestionResolution] = []
        for source in sources {
            let events = waiting.filter { $0.source.sessionID == source.sessionID }
            guard !events.isEmpty, let conversation = UUID(uuidString: source.threadID) else { continue }
            try Task.checkCancellation()
            let read = await results.results(
                sessionID: conversation, workingDirectory: source.directory,
                configurationDirectory: source.configuration,
            )
            for event in events {
                guard let id = event.source.questionID else { continue }
                // An answered dialog, or a reply the session went on from with a new turn.
                let continued = read.continued[id]
                guard read.answered.contains(id) || continued != nil else { continue }
                var resolution = CockpitInboxQuestionResolution(
                    sessionID: source.sessionID, accountID: source.accountID,
                    threadID: source.threadID, occurrenceID: id,
                )
                resolution.isAnswered = read.answered.contains(id) || continued == true
                result.append(resolution)
            }
        }
        return result
    }

    /// The waiting questions of `sources`' current bindings. SQL narrows the pages to waiting questions:
    /// every pass decoded all settled ones before (W4, build 2011).
    private func waitingQuestions(
        of sources: [CockpitClaudeInboxSource], persistence: any InboxPersistence,
    ) async throws -> [InboxEvent] {
        let bindings = Dictionary(sources.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        var waiting: [InboxEvent] = [], offset = 0
        while true {
            try Task.checkCancellation()
            let page = try await persistence.inboxPage(.init(
                filter: .all, kind: .question, status: .waiting, offset: offset, limit: 200,
            ))
            waiting += page.items.compactMap { item in
                let source = item.event.source
                guard item.event.status == .waiting, let id = source.sessionID, let binding = bindings[id],
                      source.accountID == binding.accountID, source.threadID == binding.threadID,
                      source.questionID?.isEmpty == false else { return nil }
                return item.event
            }
            guard page.hasMore, !page.items.isEmpty else { return waiting }
            offset += page.items.count
        }
    }
}
