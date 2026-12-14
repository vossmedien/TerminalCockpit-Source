import CodexAppServerClient
import CodexAppServerProtocol

extension CodexOrchestrationRuntime {
    /// Item excerpts can be partial even though the native turn listing confirms completion.
    static func latestCompletedTurnID(_ turns: [TurnRecord]) -> String? {
        guard let latest = turns.first, statusString(latest.status) == "completed", !latest.id.isEmpty
        else { return nil }
        return latest.id
    }

    static func itemsUnsupported(_ error: Error) -> Bool {
        guard case let CodexAppServerError.server(code, message) = error else { return false }
        return code == -32601 && message.contains("thread/items/list is not supported yet")
    }

    static func itemReadUnavailable(_ error: Error) -> Bool {
        if itemsUnsupported(error) {
            return true
        }
        if case CodexAppServerError.frameTooLarge = error {
            return true
        }
        return false
    }

    func finalTextForReconcile(
        client: CodexAppServerClient, evaluation: EvaluationKey, turn: TurnRecord,
    ) async throws -> String? {
        let final: String?
        do {
            let read = try await Self.readItems(
                client: client, threadID: evaluation.threadID, turn: turn, types: ["agentMessage"],
            )
            final = Self.finalAgentText(from: read.turn.items) ?? finalTextCache[evaluation]
        } catch where Self.itemReadUnavailable(error) {
            // The summary has the final assistant item, but cannot prove intermediate tool/user items.
            do {
                let summary = try await client.listTurns(
                    threadID: evaluation.threadID, limit: 1, sortDirection: .descending, itemsView: .summary,
                )
                final = summary.data.first(where: { $0.id == evaluation.turnID })
                    .flatMap { Self.finalAgentText(from: $0.items) } ?? finalTextCache[evaluation]
            } catch CodexAppServerError.frameTooLarge {
                final = finalTextCache[evaluation]
            }
        }
        return final
    }

    /// Full proof reads fail at the bound; context windows expose omissions to their caller.
    /// One item per frame: observed native tool items reach 6.5 MiB, so eight can exceed 16 MiB.
    static func readItems(
        client: CodexAppServerClient, threadID: String, turn: TurnRecord,
        types: Set<String>? = nil, windowLimit: Int? = nil, sortDirection: ThreadTurnsSortDirection? = nil,
        maximumPages: Int = 512, untilUserMarker: String? = nil,
    ) async throws -> (turn: TurnRecord, complete: Bool, pagesRead: Int) {
        var items: [JSONValue] = []
        var cursor: String?
        var cursors = Set<String>(), identities = Set<String>()
        var count = 0
        var markerFound = false
        for pageIndex in 0 ..< maximumPages {
            try Task.checkCancellation()
            let page = try await client.listThreadItems(
                threadID: threadID, turnID: turn.id, cursor: cursor, limit: 1,
                sortDirection: sortDirection ?? (windowLimit == nil ? .ascending : .descending),
            )
            for entry in page.data {
                guard entry.turnId == turn.id, let fields = entry.item.objectValue,
                      let id = fields["id"]?.stringValue, !id.isEmpty, identities.insert(id).inserted,
                      let type = fields["type"]?.stringValue else {
                    throw CodexAppServerError.invalidMessage("orchestration_item_identity_mismatch")
                }
                count += 1
                if let untilUserMarker {
                    markerFound = markerFound || Self.userText(entry.item)?.contains(untilUserMarker) == true
                }
                if types?.contains(type) ?? true {
                    items.append(windowLimit == nil ? entry.item : contextItem(entry.item))
                }
            }
            if page.nextCursor == nil || markerFound || windowLimit.map({ count >= $0 }) == true {
                return (TurnRecord(
                    id: turn.id, status: turn.status,
                    items: windowLimit == nil ? items : items.reversed(),
                    startedAt: turn.startedAt, completedAt: turn.completedAt,
                ), page.nextCursor == nil, pageIndex + 1)
            }
            guard let next = page.nextCursor, !next.isEmpty, cursors.insert(next).inserted else {
                throw CodexAppServerError.invalidMessage("orchestration_item_cursor_cycle")
            }
            cursor = next
        }
        throw CodexAppServerError.invalidMessage("orchestration_item_search_limit")
    }

    /// At most two item RPCs per turn: original instruction plus current output. The gap is
    /// explicitly partial, so a possible steered user message is never treated as absent.
    static func readContextTurns(
        client: CodexAppServerClient, threadID: String, turns: [TurnRecord], includesOldest: Bool = false,
    ) async throws -> (turns: [TurnRecord], complete: Bool) {
        do {
            return try await readPagedContextTurns(
                client: client, threadID: threadID, turns: turns, includesOldest: includesOldest,
            )
        } catch where itemReadUnavailable(error) {
            // Some original managed backends expose metadata but reject item pagination.
            // Summary contains only the first user and final agent item; it is context, never full proof.
            do {
                let page = try await client.listTurns(
                    threadID: threadID, limit: max(turns.count, 1), sortDirection: .descending,
                    itemsView: .summary,
                )
                guard Set(page.data.map(\.id)).count == page.data.count else {
                    return (metadataTurns(turns), false)
                }
                let byID = Dictionary(uniqueKeysWithValues: page.data.map { ($0.id, $0) })
                return (turns.map { turn in
                    TurnRecord(
                        id: turn.id, status: turn.status,
                        items: byID[turn.id]?.items.map(contextItem) ?? [],
                        startedAt: turn.startedAt, completedAt: turn.completedAt,
                    )
                }, false)
            } catch CodexAppServerError.frameTooLarge {
                return (metadataTurns(turns), false)
            }
        }
    }

    private static func metadataTurns(_ turns: [TurnRecord]) -> [TurnRecord] {
        turns.map { turn in
            TurnRecord(
                id: turn.id, status: turn.status,
                startedAt: turn.startedAt, completedAt: turn.completedAt,
            )
        }
    }

    private static func readPagedContextTurns(
        client: CodexAppServerClient, threadID: String, turns: [TurnRecord], includesOldest: Bool,
    ) async throws -> (turns: [TurnRecord], complete: Bool) {
        var loaded: [TurnRecord] = []
        var complete = true
        for turn in turns {
            let newest = try await readItems(client: client, threadID: threadID, turn: turn, windowLimit: 1)
            var items = newest.turn.items
            if includesOldest, !newest.complete {
                let oldest = try await readItems(
                    client: client, threadID: threadID, turn: turn, windowLimit: 1, sortDirection: .ascending,
                )
                let newestIDs = Set(items.compactMap { $0.objectValue?["id"]?.stringValue })
                items = oldest.turn.items
                    .filter { !newestIDs.contains($0.objectValue?["id"]?.stringValue ?? "") } + items
            }
            loaded.append(.init(
                id: turn.id, status: turn.status, items: items, startedAt: turn.startedAt,
                completedAt: turn.completedAt,
            ))
            complete = complete && newest.complete
        }
        return (loaded, complete)
    }

    static func messages(from turns: [TurnRecord], maximumItems: Int) -> [String] {
        let newest = Array(turns.lazy.flatMap { $0.items.reversed() }.prefix(maximumItems))
        return newest.reversed().compactMap(message(from:)).map {
            $0.count <= 4000 ? $0 : String($0.prefix(
                4000,
            )) + " [Text clipped; use exact turn response for full evidence.]"
        }
    }

    /// Preserve decision texts in full; discard bulky tool bodies after each bounded frame.
    private static func contextItem(_ item: JSONValue) -> JSONValue {
        guard var fields = item.objectValue else { return item }
        switch fields["type"]?.stringValue {
        case "userMessage", "agentMessage": return item
        case "commandExecution":
            fields = fields
                .filter { ["id", "type", "command", "cwd", "status", "exitCode", "durationMs"].contains($0.key) }
            if let output = item.objectValue?["aggregatedOutput"]?.stringValue {
                fields["aggregatedOutput"] = .string(String(output.suffix(2000)))
            }
        case "fileChange":
            fields = fields.filter { ["id", "type", "status"].contains($0.key) }
            fields["changes"] = .array((item.objectValue?["changes"]?.arrayValue ?? []).map {
                .object(($0.objectValue ?? [:]).filter { ["path", "kind"].contains($0.key) })
            })
        case "reasoning": fields = fields.filter { ["id", "type", "summary"].contains($0.key) }
        default: fields = fields.filter { ["id", "type"].contains($0.key) }
        }
        return .object(fields)
    }
}
