import CoreDomain
import Foundation

extension GitHubBoardAdapter: BoardIntakePort {
    /// Creates the issue (REST), adds it to the project and sets `Status` = „Eingang“ (GraphQL). Only
    /// after the allowlist check and never with the token in the text, like `comment`. The three steps are
    /// not transactional: when the issue exists but could not be put on the board, the error names its
    /// number (`issueNotOnBoard`) and the caller must not create it again.
    public func createIssue(repository: String, title: String, body: String) async throws -> BoardIssueReference {
        guard allowsRepository(repository) else {
            throw GitHubBoardError.repositoryNotAllowed(repository)
        }
        let token = try await tokenSource.token()
        guard !title.contains(token), !body.contains(token) else { throw GitHubBoardError.secretInPayload }
        let payload = try JSONSerialization.data(withJSONObject: ["title": title, "body": body])
        let (repository, response) = try await postIssue(repository, payload: payload)
        guard let created = try? JSONDecoder().decode(CreatedIssue.self, from: response.body), created.number > 0 else {
            throw GitHubBoardError.malformedResponse
        }
        let reference = BoardIssueReference(repository: repository, number: created.number)
        do {
            let added: AddedItem = try await graphQL(
                Self.addToProject, variables: ["project": configuration.projectID, "content": created.nodeID],
            )
            guard let itemID = added.addProjectV2ItemById?.item?.id else { throw GitHubBoardError.malformedResponse }
            let probe = BoardItem(reference: reference, title: title, column: .zugeordnet, revision: "")
            var inbox = probe
            inbox.column = .eingang
            let updates = try await fieldUpdates(from: probe, to: inbox)
            try await applyUpdates(updates, projectItemID: itemID)
        } catch {
            throw GitHubBoardError.issueNotOnBoard(created.number)
        }
        return reference
    }

    /// A known rename writes to the current name; GitHub redirects only reads of an old one (#31), so
    /// a redirected write is resolved once and sent again under the repository's current name.
    private func postIssue(_ repository: String, payload: Data) async throws -> (String, BoardHTTPResponse) {
        var target = repositories.knows(repository) ? knownNames(of: repository)[0] : repository.lowercased()
        do {
            guard allowsRepository(target) else { throw GitHubBoardError.repositoryNotAllowed(target) }
            return try await (
                target,
                send(method: "POST", path: "/repos/\(target)/issues", body: payload, reference: nil),
            )
        } catch let GitHubBoardError.http(status) where [301, 307, 308].contains(status) {
            let current = await currentName(of: target)
            guard current != target.lowercased(), allowsRepository(current) else { throw GitHubBoardError.http(status) }
            target = current
            return try await (
                target,
                send(method: "POST", path: "/repos/\(target)/issues", body: payload, reference: nil),
            )
        }
    }

    struct CreatedIssue: Decodable {
        var number: Int
        var nodeID: String

        enum CodingKeys: String, CodingKey {
            case number
            case nodeID = "node_id"
        }
    }

    struct AddedItem: Decodable {
        struct Item: Decodable { var id: String? }
        struct Added: Decodable { var item: Item? }

        var addProjectV2ItemById: Added?
    }

    static let addToProject = """
    mutation($project: ID!, $content: ID!) { \
    addProjectV2ItemById(input: {projectId: $project, contentId: $content}) { item { id } } }
    """
}

public extension GitHubBoardAdapter {
    /// One GET on a REST path that follows no redirect (TC#177): an issue transferred out of the intake
    /// repository answers 301, and its caller reads the destination from `location` itself. Status, headers
    /// and body come back as GitHub sent them; the token stays in this adapter.
    static func unredirectedGET(
        _ path: String, tokenSource: any BoardTokenSource,
        transport: any BoardHTTPTransport = URLSessionBoardTransport(),
    ) async throws -> BoardHTTPResponse {
        let token = try await tokenSource.token()
        return try await transport.send(BoardHTTPRequest(method: "GET", path: path, headers: [
            "Authorization": "Bearer \(token)", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "TerminalCockpit-Board",
        ]))
    }
}
