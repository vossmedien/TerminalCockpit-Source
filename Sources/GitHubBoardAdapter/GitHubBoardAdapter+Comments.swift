import CoreDomain
import Foundation

public extension GitHubBoardAdapter {
    /// Ceiling: ten pages of 100 comments; a longer thread is cut off here.
    internal static let commentPages = 10

    func comments(of reference: BoardIssueReference) async throws -> [String] {
        try authorize(reference)
        var bodies: [String] = []
        for page in 1 ... Self.commentPages {
            let path = issuePath(reference) + "/comments?per_page=\(Self.pageSize)&page=\(page)"
            let response = try await send(method: "GET", path: path, reference: reference)
            guard let rows = try? JSONDecoder().decode([CommentRow].self, from: response.body) else {
                throw GitHubBoardError.malformedResponse
            }
            bodies += rows.map { $0.body ?? "" }
            guard rows.count == Self.pageSize else { break }
        }
        return bodies
    }
}

extension GitHubBoardAdapter {
    struct CommentRow: Decodable {
        var body: String?
    }
}
