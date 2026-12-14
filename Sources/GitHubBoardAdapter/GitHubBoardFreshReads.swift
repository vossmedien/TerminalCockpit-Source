import CoreDomain

/// TC#182: the board as a start's admission reads it. A Status move in the project alone leaves the issue's
/// ETag as it is, so the conditional `item` answers 304 with the cached column; a start would be refused
/// with a column the board no longer shows. Here every item read is forced (`poll(_, force: true)`, one REST
/// and one GraphQL request; a start takes a few) and refreshes the cache, so the next conditional read of
/// the 60-s poll answers with the fresh column. The poll itself keeps its conditional reads.
public struct GitHubBoardFreshReads: BoardPort {
    public let adapter: GitHubBoardAdapter

    public func item(_ reference: BoardIssueReference) async throws -> BoardItem {
        try await adapter.poll(reference, force: true).item
    }

    public func write(_ item: BoardItem, expectedRevision: String) async throws -> BoardItem {
        try await adapter.write(item, expectedRevision: expectedRevision)
    }

    public func comment(on reference: BoardIssueReference, text: String) async throws {
        try await adapter.comment(on: reference, text: text)
    }
}

public extension GitHubBoardAdapter {
    /// This adapter with forced item reads, for a start's admission (TC#182).
    nonisolated var freshReads: GitHubBoardFreshReads {
        GitHubBoardFreshReads(adapter: self)
    }
}
