import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime: OrchestrationTurnResponseReading {
    public func turnResponse(
        for context: OrchestrationSessionContext, turnID: String, marker: String,
    ) async throws -> OrchestrationTurnResponse? {
        guard let threadID = context.identity.threadID, attachedContexts[context.identity] != nil else {
            throw OrchestrationError.notManaged
        }
        let connection = try await connection(for: context.identity.accountID)
        let page = try await connection.client.listTurns(
            threadID: threadID, limit: 12, sortDirection: .descending, itemsView: .notLoaded,
        )
        let recent = Array(page.data.reversed())
        let metadata: [TurnRecord] = if let original = recent.firstIndex(where: { $0.id == turnID }) {
            // These native metadata rows are contiguous from the accepted turn to the newest.
            Array(recent[original...])
        } else {
            // The original remains directly readable, but a gap to recent turns proves nothing.
            [.init(id: turnID, status: .string("unknown"))]
        }
        let turns = try await Self.readResponseTurns(
            client: connection.client, threadID: threadID, metadata: metadata, marker: marker,
        )
        return Self.response(in: turns, turnID: turnID, marker: marker)
    }

    static func readResponseTurns(
        client: CodexAppServerClient, threadID: String, metadata: [TurnRecord], marker: String,
    ) async throws -> [TurnRecord] {
        let needle = marker.trimmingCharacters(in: .whitespacesAndNewlines)
        let newestFirst = !needle.isEmpty
        var turns: [TurnRecord] = []
        var remainingPages = 512
        for turn in newestFirst ? Array(metadata.reversed()) : metadata {
            guard remainingPages > 0 else {
                throw CodexAppServerError.invalidMessage("orchestration_item_search_limit")
            }
            // An unavailable read must propagate: the controller retains any earlier reply.
            let read = try await Self.readItems(
                client: client, threadID: threadID, turn: turn, types: ["userMessage", "agentMessage"],
                sortDirection: newestFirst ? .descending : .ascending, maximumPages: remainingPages,
                untilUserMarker: newestFirst ? needle : nil,
            )
            let chronological = newestFirst ? TurnRecord(
                id: turn.id, status: turn.status, items: Array(read.turn.items.reversed()),
                startedAt: turn.startedAt, completedAt: turn.completedAt,
            ) : read.turn
            if newestFirst {
                turns.insert(chronological, at: 0)
            } else {
                turns.append(chronological)
            }
            remainingPages -= read.pagesRead
            if newestFirst, read.turn.items.contains(where: { Self.userText($0)?.contains(needle) == true }) {
                break
            }
        }
        return turns
    }

    /// Finds the delivered message by its text (without one, by its turn) in the recent turns,
    /// oldest first, and returns the first final answer written after it. While nothing final exists, the
    /// newest progress note is returned. An absent marker remains unknown; it cannot complete delivery.
    static func response(in turns: [TurnRecord], turnID: String, marker: String) -> OrchestrationTurnResponse {
        let needle = marker.trimmingCharacters(in: .whitespacesAndNewlines)
        var start: (turn: Int, item: Int)?
        for (turnIndex, turn) in turns.enumerated() {
            for (itemIndex, item) in turn.items.enumerated()
                where !needle.isEmpty && userText(item)?.contains(needle) == true {
                start = (turnIndex, itemIndex + 1)
            }
        }
        // Without a marker the delivery's own turn is the start. A marker that is not there yet
        // was steered into a running turn and is still queued: starting at that turn would pick
        // up the answer to the previous message.
        if needle.isEmpty, let index = turns.firstIndex(where: { $0.id == turnID }) {
            start = (index, 0)
        }
        guard let start else {
            return .init(text: nil, isComplete: false)
        }
        var progress: String?
        for turnIndex in start.turn ..< turns.count {
            let items = turns[turnIndex].items
            let first = turnIndex == start.turn ? start.item : 0
            for item in items.dropFirst(first) {
                guard let message = agentMessage(item) else { continue }
                if message.isFinal {
                    return .init(text: message.text, isComplete: true)
                }
                progress = message.text
            }
        }
        return .init(text: progress, isComplete: false)
    }

    static func response(from turn: TurnRecord) -> OrchestrationTurnResponse {
        response(in: [turn], turnID: turn.id, marker: "")
    }

    static func userText(_ item: JSONValue) -> String? {
        guard let object = item.objectValue, object["type"]?.stringValue == "userMessage" else { return nil }
        return object["content"]?.arrayValue?.compactMap { $0.objectValue?["text"]?.stringValue }
            .joined(separator: "\n")
    }

    private static func agentMessage(_ item: JSONValue) -> (text: String, isFinal: Bool)? {
        guard let object = item.objectValue, object["type"]?.stringValue == "agentMessage",
              let text = object["text"]?.stringValue, !text.isEmpty
        else { return nil }
        let phase = object["phase"]?.stringValue
        return (text, phase == nil || phase == "final_answer")
    }
}
