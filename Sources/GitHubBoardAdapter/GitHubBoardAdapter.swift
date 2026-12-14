import CoreDomain
import Foundation

public struct GitHubBoardConfiguration: Equatable, Sendable {
    /// Node id of the organisation project "Cockpit" (Projects v2).
    public var projectID: String
    public var allowlist: BoardRepositoryAllowlist

    public init(projectID: String, allowlist: BoardRepositoryAllowlist) {
        self.projectID = projectID
        self.allowlist = allowlist
    }
}

/// Result of a conditional poll: `changed` is true only when the item really differs from the cache.
public struct BoardPoll: Equatable, Sendable {
    public var item: BoardItem
    public var changed: Bool
}

/// `BoardPort` against GitHub Issues and Projects v2. GitHub stays the truth (plan §9.2): a write against
/// an older revision throws `staleRevision`, the caller (`BoardWorkflow`) re-reads and retries once.
public actor GitHubBoardAdapter: BoardPort {
    struct CacheEntry {
        var etag: String?
        var item: BoardItem
    }

    public nonisolated let configuration: GitHubBoardConfiguration
    let transport: any BoardHTTPTransport
    let tokenSource: any BoardTokenSource
    var cache: [BoardIssueReference: CacheEntry] = [:]
    var fieldMetadata: [String: ProjectField]?
    /// Last listing returned by `items()`; `refreshIfChanged` compares against it.
    var listing: [BoardItem]?
    /// Closed issues the last `items()` found outside "Erledigt" (TC#188); the board slot moves them there.
    public internal(set) var closedOutsideDone: [BoardItem] = []
    /// Stable ids of the allowlisted repositories, so a rename keeps them on the board (#31).
    var repositories = BoardRepositoryRegistry()
    /// The meter a `Retry-After` refusal is noted in, so its reset is the one AppShell shows (TC#198).
    let rateLimits: BoardRateLimitMeter
    let now: @Sendable () -> Date
    /// TC#200: the listing cadence of `refreshIfChanged`, 60 s up to 5 min; nil means due now.
    var listingInterval = GitHubBoardAdapter.minimumListingInterval
    var listingDueAt: Date?

    struct ProjectField {
        var id: String
        var options: [String: String]
    }

    public init(
        configuration: GitHubBoardConfiguration, transport: any BoardHTTPTransport = URLSessionBoardTransport(),
        tokenSource: any BoardTokenSource, rateLimits: BoardRateLimitMeter = .shared,
        now: @escaping @Sendable () -> Date = { Date() },
    ) {
        self.configuration = configuration
        self.transport = transport
        self.tokenSource = tokenSource
        self.rateLimits = rateLimits
        self.now = now
    }

    /// The adapter for a changed `board.json` (TC#168): same transport and token source, and what it learned
    /// about repositories (renames, refused ids) stays. Calls in flight on this one finish under its own
    /// project and allowlist; the first listing of the new one counts as changed.
    public func successor(for next: GitHubBoardConfiguration) -> GitHubBoardAdapter {
        GitHubBoardAdapter(successorOf: self, configuration: next, repositories: repositories)
    }

    private init(
        successorOf previous: GitHubBoardAdapter, configuration: GitHubBoardConfiguration,
        repositories: BoardRepositoryRegistry,
    ) {
        self.configuration = configuration
        transport = previous.transport
        tokenSource = previous.tokenSource
        rateLimits = previous.rateLimits
        now = previous.now
        self.repositories = repositories
        self.repositories.restrict(to: configuration.allowlist)
    }

    public func item(_ reference: BoardIssueReference) async throws -> BoardItem {
        try await poll(reference).item
    }

    /// Conditional read (AC-12). The REST issue is requested with `If-None-Match`; a 304 returns the cache
    /// without any GraphQL call or reprocessing and does not count against the rate limit. `force` skips
    /// the condition: a Status move in the project alone may not change the issue's ETag, so the app
    /// forces a full read at a slower cadence.
    public func poll(_ reference: BoardIssueReference, force: Bool = false) async throws -> BoardPoll {
        try authorize(reference)
        let cached = cache[reference]
        var headers: [String: String] = [:]
        if !force, let etag = cached?.etag, cached != nil {
            headers["If-None-Match"] = etag
        }
        let response = try await send(method: "GET", path: issuePath(reference), headers: headers, reference: reference)
        if response.status == 304 {
            guard let cached else { throw GitHubBoardError.malformedResponse }
            return BoardPoll(item: cached.item, changed: false)
        }
        let fresh = try await fetchFull(reference).item
        cache[reference] = CacheEntry(etag: response.headers["etag"], item: fresh)
        return BoardPoll(item: fresh, changed: cached?.item != fresh)
    }

    public func write(_ item: BoardItem, expectedRevision: String) async throws -> BoardItem {
        try authorize(item.reference)
        let current = try await fetchFull(item.reference)
        guard current.item.revision == expectedRevision else {
            throw BoardPortError.staleRevision(item.reference)
        }
        let updates = try await fieldUpdates(from: current.item, to: item)
        let labels = Self.addedCockpitLabels(from: current.item, to: item)
        let removed = Self.removedCockpitLabels(from: current.item, to: item)
        let opens = current.item.isClosed && !item.isClosed
        guard !updates.isEmpty || !labels.isEmpty || !removed.isEmpty || opens else { return current.item }
        // Open first: a closed issue in "Briefing" would be moved back to "Erledigt" by the next pass (TC#280).
        if opens {
            try await openIssue(item.reference)
        }
        if !updates.isEmpty {
            try await applyUpdates(updates, projectItemID: current.projectItemID)
        }
        if !labels.isEmpty {
            let body = try JSONSerialization.data(withJSONObject: ["labels": labels])
            _ = try await send(
                method: "POST",
                path: issuePath(item.reference) + "/labels",
                body: body,
                reference: item.reference,
            )
        }
        try await deleteLabels(removed, of: item.reference)
        let written = try await fetchFull(item.reference).item
        cache[item.reference] = CacheEntry(etag: nil, item: written)
        return written
    }

    public func comment(on reference: BoardIssueReference, text: String) async throws {
        try authorize(reference)
        let token = try await tokenSource.token()
        guard !text.contains(token) else { throw GitHubBoardError.secretInPayload }
        let body = try JSONSerialization.data(withJSONObject: ["body": text])
        _ = try await send(method: "POST", path: issuePath(reference) + "/comments", body: body, reference: reference)
        cache[reference] = nil
    }

    /// The issue text, read on demand for a start (the briefing becomes the worker's order); it is not
    /// part of `BoardItem` and not cached. The allowlist applies like for every other call.
    public func body(of reference: BoardIssueReference) async throws -> String {
        try authorize(reference)
        let response = try await send(method: "GET", path: issuePath(reference), reference: reference)
        guard let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            throw GitHubBoardError.malformedResponse
        }
        return object["body"] as? String ?? ""
    }

    // MARK: Plumbing

    func authorize(_ reference: BoardIssueReference) throws {
        guard allowsRepository(reference.repository), reference.number > 0 else {
            throw GitHubBoardError.repositoryNotAllowed(reference.repository)
        }
    }

    func issuePath(_ reference: BoardIssueReference) -> String {
        "/repos/\(reference.repository)/issues/\(reference.number)"
    }

    func fetchFull(_ reference: BoardIssueReference) async throws -> ResolvedBoardItem {
        let parts = reference.repository.split(separator: "/").map(String.init)
        let payload: GitHubBoardGraphQL.IssuePayload = try await graphQL(
            GitHubBoardGraphQL.readIssue, variables: ["owner": parts[0], "name": parts[1], "number": reference.number],
        )
        guard let issue = payload.repository?.issue else { throw BoardPortError.notFound(reference) }
        return try GitHubBoardMapping.resolve(issue, reference: reference, projectID: configuration.projectID)
    }

    func graphQL<Payload: Decodable>(_ query: String, variables: [String: Any]) async throws -> Payload {
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let response = try await send(method: "POST", path: "/graphql", body: body, reference: nil)
        let envelope: GitHubBoardGraphQL.Envelope<Payload>
        do {
            envelope = try JSONDecoder().decode(GitHubBoardGraphQL.Envelope<Payload>.self, from: response.body)
        } catch {
            throw GitHubBoardError.malformedResponse
        }
        // An exhausted GraphQL limit can come as HTTP 200 (TC#186).
        if envelope.errors?.isEmpty == false, Self.isRateLimit(response.body) {
            noteRetryAfter(response)
            throw GitHubBoardError.rateLimited
        }
        // Earlier mutation fields may have been written even when a later field failed.
        if Self.isMutation(query) {
            noteOwnWrite()
        }
        if let message = envelope.errors?.first?.message {
            throw await GitHubBoardError.graphQL(redact(message))
        }
        guard let data = envelope.data else { throw GitHubBoardError.malformedResponse }
        return data
    }

    /// Sends one request with the token. HTTP failures become typed errors without bodies or headers.
    func send(
        method: String, path: String, headers: [String: String] = [:], body: Data? = nil,
        reference: BoardIssueReference?,
    ) async throws -> BoardHTTPResponse {
        let token = try await tokenSource.token()
        var all = headers
        all["Authorization"] = "Bearer \(token)"
        all["Accept"] = "application/vnd.github+json"
        all["X-GitHub-Api-Version"] = "2022-11-28"
        all["User-Agent"] = "TerminalCockpit-Board"
        if body != nil {
            all["Content-Type"] = "application/json"
        }
        var response = try await transport.send(BoardHTTPRequest(method: method, path: path, headers: all, body: body))
        // A renamed repository answers its old path with a redirect (#31); follow it once, on the API only.
        if method == "GET", [301, 302, 307, 308].contains(response.status),
           let next = Self.redirectPath(response.headers["location"]) {
            response = try await transport.send(BoardHTTPRequest(method: method, path: next, headers: all))
        }
        switch response.status {
        case 200 ..< 300, 304:
            if method != "GET", path != "/graphql" {
                noteOwnWrite()
            }
            return response
        case 401: throw GitHubBoardError.unauthorized
        case 404:
            if let reference {
                throw BoardPortError.notFound(reference)
            }
            throw GitHubBoardError.http(404)
        case 403, 429: throw refusal(response)
        default: throw GitHubBoardError.http(response.status)
        }
    }

    /// Only GitHub's own rate limit type on the first error, as the message thrown; every other stays `.graphQL`.
    /// GitHub documents no error types; a refused query reads `RATE_LIMITED` (github/docs#11071), the
    /// older `RATE_LIMIT` stays recognised.
    static func isRateLimit(_ body: Data) -> Bool {
        struct Types: Decodable {
            var errors: [Failure]?

            struct Failure: Decodable {
                var type: String?
            }
        }
        let types = try? JSONDecoder().decode(Types.self, from: body)
        return ["RATE_LIMITED", "RATE_LIMIT"].contains(types?.errors?.first?.type ?? "")
    }

    private func redact(_ message: String) async -> String {
        guard let token = try? await tokenSource.token() else { return message }
        return message.replacingOccurrences(of: token, with: "[redacted]")
    }
}

/// The labels and issue state `write` changes besides the project fields (plan §7.2, TC#280).
extension GitHubBoardAdapter {
    /// The cockpit adds only the labels it owns (`wiedereroeffnet` on „Noch kaputt“, `rueckfrage` on intake,
    /// `umgesetzt` on TC#250 alignment); all others stay with the board.
    static func addedCockpitLabels(from old: BoardItem, to new: BoardItem) -> [String] {
        [BoardLabel.reopened, BoardIntakeLabel.clarification, BoardLabel.delivered].filter { label in
            let lower = label.lowercased()
            return new.labels.contains { $0.lowercased() == lower }
                && !old.labels.contains { $0.lowercased() == lower }
        }
    }

    /// The one label the cockpit removes: `umgesetzt` (any case), which a reopen voids.
    static func removedCockpitLabels(from old: BoardItem, to new: BoardItem) -> [String] {
        old.labels.filter { BoardLabel.isDelivered($0) && !new.labels.contains($0) }.sorted()
    }

    /// Reopen only: the adapter never closes an issue.
    func openIssue(_ reference: BoardIssueReference) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["state": "open"])
        _ = try await send(method: "PATCH", path: issuePath(reference), body: body, reference: reference)
    }

    func deleteLabels(_ labels: [String], of reference: BoardIssueReference) async throws {
        for label in labels {
            let name = label.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? label
            let path = issuePath(reference) + "/labels/" + name
            do {
                _ = try await send(method: "DELETE", path: path, reference: reference)
            } catch BoardPortError.notFound { /* Removed meanwhile on GitHub; a vanished issue still fails re-read. */ }
        }
    }
}
