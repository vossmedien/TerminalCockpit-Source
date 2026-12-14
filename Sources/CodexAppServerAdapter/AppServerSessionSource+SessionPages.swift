import CodexAppServerClient
import CodexAppServerProtocol

extension AppServerSessionSource {
    /// Large saved previews can exceed the frame bound even without loading turns. Retry the
    /// same cursor with fewer records; a single oversized record still fails without clipping.
    nonisolated(nonsending) static func readBoundedSessionPage(
        cursor: String?, archived: Bool, limit: Int,
        read: (ThreadListParams) async throws -> ThreadListResult,
    ) async throws -> ThreadListResult {
        var pageLimit = limit
        while true {
            do {
                return try await read(.init(
                    cursor: cursor, limit: pageLimit, sourceKinds: ThreadListParams.allSourceKinds,
                    archived: archived, useStateDbOnly: true, sortDirection: "desc", sortKey: "updated_at",
                ))
            } catch let error as CodexAppServerError {
                guard case .frameTooLarge = error, pageLimit > 1 else { throw error }
                try Task.checkCancellation()
                pageLimit = max(1, pageLimit / 2)
            }
        }
    }
}
