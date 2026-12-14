import CoreDomain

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
    nonisolated var freshReads: GitHubBoardFreshReads {
        GitHubBoardFreshReads(adapter: self)
    }
}
