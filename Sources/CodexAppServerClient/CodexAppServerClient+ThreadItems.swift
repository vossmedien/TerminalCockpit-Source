import CodexAppServerProtocol
import Foundation

public extension CodexAppServerClient {
    /// Reads full persisted items in small pages without loading or resuming the thread.
    func listThreadItems(
        threadID: String, turnID: String? = nil, cursor: String? = nil,
        limit: Int = 8, sortDirection: ThreadTurnsSortDirection = .ascending,
        timeout: Duration = .seconds(15),
    ) async throws -> ThreadItemsListResult {
        if let terminalFailure {
            throw terminalFailure
        }
        guard initialized else { throw CodexAppServerError.notInitialized }
        if threadItemsUnsupported {
            throw CodexAppServerError.server(code: -32601, message: "thread/items/list is not supported yet")
        }
        let params = ThreadItemsListParams(
            threadId: threadID, turnId: turnID, cursor: cursor,
            limit: limit, sortDirection: sortDirection,
        )
        // The wire reader already decoded full item bodies. Retain those values instead of
        // serializing and decoding them again merely to read pagination and entry metadata.
        let value: JSONValue
        do {
            value = try await sendRequest(
                method: "thread/items/list",
                params: JSONValue.wrapping(params), timeout: timeout,
            )
        } catch let error as CodexAppServerError {
            if case let .server(code, message) = error,
               code == -32601, message.contains("thread/items/list is not supported yet") {
                threadItemsUnsupported = true
            }
            throw error
        }
        return try ThreadItemsListResult.retainingItems(from: value)
    }
}
