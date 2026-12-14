import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

enum ProbeThreadCatalog {
    struct Page: Sendable {
        let threadIDs: Set<String>
        let nextCursor: String?
    }

    static func threadIDs(
        client: CodexAppServerClient,
        cwd: URL,
    ) async throws -> Set<String> {
        try await collect { cursor in
            let result = try await client.listThreads(.init(
                cursor: cursor,
                limit: 100,
                sourceKinds: ThreadListParams.allSourceKinds,
                cwd: cwd.path,
            ))
            return Page(
                threadIDs: Set(result.data.map(\.id)),
                nextCursor: result.nextCursor,
            )
        }
    }

    static func collect(
        maximumPages: Int = 100,
        loadPage: @Sendable (String?) async throws -> Page,
    ) async throws -> Set<String> {
        guard maximumPages > 0 else {
            throw CodexAppServerError.invalidMessage("thread_catalog_page_limit_invalid")
        }
        var cursor: String?
        var threadIDs = Set<String>()
        var seenCursors = Set<String>()
        for _ in 0 ..< maximumPages {
            let page = try await loadPage(cursor)
            threadIDs.formUnion(page.threadIDs)
            guard let nextCursor = page.nextCursor else { return threadIDs }
            guard !nextCursor.isEmpty, seenCursors.insert(nextCursor).inserted else {
                throw CodexAppServerError.invalidMessage("thread_catalog_cursor_invalid")
            }
            cursor = nextCursor
        }
        throw CodexAppServerError.invalidMessage("thread_catalog_page_limit_exceeded")
    }
}
