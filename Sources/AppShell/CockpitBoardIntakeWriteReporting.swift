import BoardFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter

/// Report the write itself: reopening can comment before a failed status write,
/// and applying a reported exit can succeed without writing it again.
struct IntakeWriteReportingBoard<Base: BoardPort>: BoardPort {
    let base: Base
    let didWrite: @MainActor @Sendable () async -> Void

    func item(_ reference: BoardIssueReference) async throws -> BoardItem {
        try await base.item(reference)
    }

    func write(_ item: BoardItem, expectedRevision: String) async throws -> BoardItem {
        let written = try await base.write(item, expectedRevision: expectedRevision)
        await didWrite()
        return written
    }

    func comment(on reference: BoardIssueReference, text: String) async throws {
        try await base.comment(on: reference, text: text)
        await didWrite()
    }
}

extension IntakeWriteReportingBoard: BoardIntakePort where Base: BoardIntakePort {
    func items() async throws -> [BoardItem] {
        try await base.items()
    }

    func createIssue(repository: String, title: String, body: String) async throws -> BoardIssueReference {
        do {
            let reference = try await base.createIssue(repository: repository, title: title, body: body)
            await didWrite()
            return reference
        } catch let GitHubBoardError.issueNotOnBoard(number) {
            await didWrite()
            throw GitHubBoardError.issueNotOnBoard(number)
        }
    }
}
