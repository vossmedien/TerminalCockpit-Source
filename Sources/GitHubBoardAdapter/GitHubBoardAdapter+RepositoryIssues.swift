import CoreDomain
import Foundation

/// One open issue of a repository as the REST listing names it; `nodeID` adds it to the project.
public struct GitHubRepositoryIssue: Equatable, Sendable {
    public var reference: BoardIssueReference
    public var nodeID: String

    public init(reference: BoardIssueReference, nodeID: String) {
        self.reference = reference
        self.nodeID = nodeID
    }
}

/// The open issues of one repository with the ETag of their first page. The caller keeps it and hands it back
/// on the next read, so the adapter needs no store of its own.
public struct GitHubRepositoryIssues: Equatable, Sendable {
    public var repository: String
    public var etag: String?
    public var issues: [GitHubRepositoryIssue]
    /// All open issues and pull requests fit the first page; only then does its ETag stand for the whole list.
    public var onePage: Bool
    /// GitHub answered 304: these are the issues handed in, and the read cost nothing of the REST budget.
    public var unchanged: Bool
}

/// TC#196: open issues created outside the Cockpit (`gh issue create`, a journey worker) join the board. Reads
/// go through REST `GET /repos/{repo}/issues` with `If-None-Match` on the first page while all open issues fit
/// it: an unchanged page then means no new and no closed issue. Adding uses the same
/// mutation as `createIssue`, and sets `Status` only on an item that has none: never overwrites a column.
public extension GitHubBoardAdapter {
    /// Ceiling: five pages of 100 open issues per repository; a larger backlog is cut off here.
    internal static let issuePages = 5
    internal static let pageSize = 100

    func openIssues(of repository: String, cached: GitHubRepositoryIssues? = nil) async throws
        -> GitHubRepositoryIssues {
        guard allowsRepository(repository) else { throw GitHubBoardError.repositoryNotAllowed(repository) }
        let target = repositories.knows(repository) ? knownNames(of: repository)[0] : repository.lowercased()
        let previous = cached?.repository == target ? cached : nil
        var issues: [GitHubRepositoryIssue] = []
        var etag: String?
        var pages = 0
        for page in 1 ... Self.issuePages {
            var headers: [String: String] = [:]
            // Only a listing that fit one page is answered by its ETag: closing an issue on a later page leaves
            // the first page unchanged, and the cache would keep the closed issue.
            if page == 1, let previous, previous.onePage, let tag = previous.etag {
                headers["If-None-Match"] = tag
            }
            let path = "/repos/\(target)/issues?state=open&per_page=\(Self.pageSize)&page=\(page)"
            let response = try await send(method: "GET", path: path, headers: headers, reference: nil)
            if response.status == 304 {
                guard page == 1, var unchanged = previous else { throw GitHubBoardError.malformedResponse }
                unchanged.unchanged = true
                return unchanged
            }
            if page == 1 {
                etag = response.headers["etag"]
            }
            guard let rows = try? JSONDecoder().decode([OpenIssueRow].self, from: response.body) else {
                throw GitHubBoardError.malformedResponse
            }
            issues += rows.filter { $0.pullRequest == nil && $0.number > 0 }.map { row in
                let reference = BoardIssueReference(repository: target, number: row.number)
                return GitHubRepositoryIssue(reference: reference, nodeID: row.nodeID)
            }
            pages = page
            guard rows.count == Self.pageSize else { break }
        }
        return GitHubRepositoryIssues(
            repository: target, etag: etag, issues: issues, onePage: pages == 1, unchanged: false,
        )
    }

    /// Adds the issue to the project; `true` when it had no status and now holds `column`, `false` when it was
    /// already there with a status (nothing written). Two GraphQL calls at most, plus the field metadata once.
    @discardableResult
    func addToBoard(_ issue: GitHubRepositoryIssue, column: BoardColumn) async throws -> Bool {
        try authorize(issue.reference)
        let added: AddedWithStatus = try await graphQL(
            Self.addWithStatus, variables: ["project": configuration.projectID, "content": issue.nodeID],
        )
        guard let item = added.addProjectV2ItemById?.item, let itemID = item.id else {
            throw GitHubBoardError.malformedResponse
        }
        guard item.fieldValueByName?.name == nil else { return false }
        let probe = BoardItem(reference: issue.reference, title: "", column: .zugeordnet, revision: "")
        var target = probe
        target.column = column
        let updates = try await fieldUpdates(from: probe, to: target)
        try await applyUpdates(updates, projectItemID: itemID)
        return true
    }
}

extension GitHubBoardAdapter {
    struct OpenIssueRow: Decodable {
        struct PullRequest: Decodable {}

        var number: Int
        var nodeID: String
        var pullRequest: PullRequest?

        enum CodingKeys: String, CodingKey {
            case number
            case nodeID = "node_id"
            case pullRequest = "pull_request"
        }
    }

    struct AddedWithStatus: Decodable {
        struct Status: Decodable { var name: String? }
        struct Item: Decodable {
            var id: String?
            var fieldValueByName: Status?
        }

        struct Added: Decodable { var item: Item? }

        var addProjectV2ItemById: Added?
    }

    /// GitHub returns the existing item when the issue is already on the project, with its current status.
    static let addWithStatus = """
    mutation($project: ID!, $content: ID!) { \
    addProjectV2ItemById(input: {projectId: $project, contentId: $content}) { item { id \
    fieldValueByName(name: "Status") { ... on ProjectV2ItemFieldSingleSelectValue { name } } } } }
    """
}
