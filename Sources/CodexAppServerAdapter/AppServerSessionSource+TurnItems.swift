import CodexAppServerClient
import CodexAppServerProtocol

extension AppServerSessionSource {
    /// Retains requested full item types while discarding unrelated tool bodies after each page.
    /// Incomplete or inconsistent pagination fails instead of becoming an absent message/result.
    func readTurnItems(threadID: String, turnID: String, matchingTypes: Set<String>) async throws -> [JSONValue] {
        let client = try await appServerConnection()
        return try await Self.readTurnItems(client: client, threadID: threadID, turnID: turnID, types: matchingTypes)
    }

    static func readTurnItems(
        client: CodexAppServerClient, threadID: String, turnID: String, types: Set<String>,
    ) async throws -> [JSONValue] {
        let result = try await readTurnItemPages(
            client: client, threadID: threadID, turnID: turnID, types: types,
            sortDirection: .ascending, maximumPages: 512, maximumItems: nil,
        )
        guard !result.hasEarlierItems else {
            throw CodexAppServerError.invalidMessage("native_item_search_limit")
        }
        return result.items
    }

    /// Bounded context reads intentionally retain only the newest visible items. Unlike result
    /// and input proofs, an omitted older page is reported to the handoff coverage, not hidden.
    static func readNewestTurnItems(
        client: CodexAppServerClient, threadID: String, turnID: String, types: Set<String>,
        maximumItems: Int,
    ) async throws -> (items: [JSONValue], hasEarlierItems: Bool) {
        guard maximumItems > 0 else { throw CodexAppServerError.invalidMessage("native_item_invalid_limit") }
        let result = try await readTurnItemPages(
            client: client, threadID: threadID, turnID: turnID, types: types,
            sortDirection: .descending, maximumPages: 8, maximumItems: maximumItems,
        )
        return (result.items.reversed(), result.hasEarlierItems)
    }

    private static func readTurnItemPages(
        client: CodexAppServerClient, threadID: String, turnID: String, types: Set<String>,
        sortDirection: ThreadTurnsSortDirection, maximumPages: Int, maximumItems: Int?,
    ) async throws -> (items: [JSONValue], hasEarlierItems: Bool) {
        var items: [JSONValue] = []
        var cursor: String?
        var cursors = Set<String>()
        var itemIDs = Set<String>()
        for _ in 0 ..< maximumPages {
            try Task.checkCancellation()
            let page = try await client.listThreadItems(
                threadID: threadID, turnID: turnID, cursor: cursor, limit: 8, sortDirection: sortDirection,
            )
            var omittedMatchingItems = false
            for entry in page.data {
                guard entry.turnId == turnID,
                      let id = entry.item.objectValue?["id"]?.stringValue, !id.isEmpty,
                      itemIDs.insert(id).inserted,
                      let type = entry.item.objectValue?["type"]?.stringValue
                else { throw CodexAppServerError.invalidMessage("native_item_identity_mismatch") }
                if types.contains(type) {
                    if maximumItems.map({ items.count < $0 }) ?? true {
                        items.append(entry.item)
                    } else {
                        omittedMatchingItems = true
                    }
                }
            }
            if maximumItems.map({ items.count >= $0 }) == true {
                return (items, omittedMatchingItems || page.nextCursor != nil)
            }
            guard let next = page.nextCursor else { return (items, omittedMatchingItems) }
            guard !next.isEmpty, cursors.insert(next).inserted else {
                throw CodexAppServerError.invalidMessage("native_item_cursor_cycle")
            }
            cursor = next
        }
        return (items, true)
    }
}
