import CoreDomain
import Foundation

public extension GitHubBoardAdapter {
    /// Ceiling: 50 pages of 100 items. A project that large is cut off here (upgrade path: filter by
    /// status in the query); the listing then misses the rest instead of looping.
    internal static let maximumPages = 50
    /// TC#200: the listing interval doubles from one minute up to five while nothing changes.
    internal static let minimumListingInterval: TimeInterval = 60
    internal static let maximumListingInterval: TimeInterval = 300

    /// All issues of the configured project, paginated, without any repository outside the allowlist.
    /// A renamed allowlisted repository stays listed under its new name (#31).
    /// Sorted by repository and number so two listings of the same state are equal.
    func items() async throws -> [BoardItem] {
        var entries: [GitHubBoardGraphQL.ItemsPayload.Entry] = []
        var cursor: String?
        for _ in 0 ..< Self.maximumPages {
            let variables: [String: Any] = ["project": configuration.projectID, "after": cursor ?? NSNull()]
            let payload: GitHubBoardGraphQL.ItemsPayload = try await graphQL(
                GitHubBoardGraphQL.listItems, variables: variables,
            )
            guard let page = payload.node?.items else { throw GitHubBoardError.malformedResponse }
            entries += page.nodes
            guard page.pageInfo.hasNextPage, let next = page.pageInfo.endCursor else { break }
            cursor = next
        }
        await learnRepositories(from: entries)
        let registry = repositories
        let allowlist = configuration.allowlist
        let allows = { (reference: BoardIssueReference, id: Int?) in
            registry.allows(reference.repository, id: id, allowlist: allowlist) && reference.number > 0
        }
        let collected = GitHubBoardMapping.items(from: entries, allows: allows)
        closedOutsideDone = GitHubBoardMapping.closedOutsideDone(from: entries, allows: allows)
        let sorted = collected.sorted {
            ($0.reference.repository, $0.reference.number) < ($1.reference.repository, $1.reference.number)
        }
        listing = sorted
        return sorted
    }

    /// Change detection without a model turn (AC-12): reads the listing and returns it only when it
    /// differs from the last one returned (revisions include both `updatedAt` stamps). GraphQL has no
    /// conditional request, so the cost is one request per page. TC#200: before the listing is due it
    /// reads nothing and returns nil; an unchanged listing doubles the interval (60 → 120 → 240 → 300 s),
    /// a change or an own write sets it back to 60 s. A failed read leaves it due.
    func refreshIfChanged() async throws -> [BoardItem]? {
        let started = now()
        if let due = listingDueAt, started.addingTimeInterval(Self.listingSlack) < due {
            return nil
        }
        // Cleared while the listing is on its way: an own write meanwhile sets it again and wins.
        listingDueAt = nil
        let previous = listing
        let next = try await items()
        let changed = next != previous
        let wroteMeanwhile = listingDueAt != nil
        listingInterval = changed || wroteMeanwhile
            ? Self.minimumListingInterval : min(listingInterval * 2, Self.maximumListingInterval)
        let due = started.addingTimeInterval(listingInterval)
        listingDueAt = listingDueAt.map { min($0, due) } ?? due
        return changed ? next : nil
    }

    /// Lets a caller tick slightly early (timer jitter) without skipping a whole interval.
    internal static let listingSlack: TimeInterval = 5

    /// List again within a minute of an own write, including a write through another adapter instance.
    func noteOwnWrite() {
        listingInterval = Self.minimumListingInterval
        let soon = now().addingTimeInterval(listingInterval)
        listingDueAt = listingDueAt.map { min($0, soon) } ?? soon
    }

    internal static func isMutation(_ document: String) -> Bool {
        document.drop { $0.isWhitespace }.hasPrefix("mutation")
    }

    /// 429 is always a rate limit; 403 only with an empty limit or a `Retry-After` (a secondary limit refuses
    /// with 403 or 429 and may name its wait there, GitHub docs), else the token lacks the right.
    internal func refusal(_ response: BoardHTTPResponse) -> GitHubBoardError {
        let headers = response.headers
        guard response.status == 429 || headers["x-ratelimit-remaining"] == "0" || headers["retry-after"] != nil
        else { return .forbidden }
        noteRetryAfter(response)
        return .rateLimited
    }

    /// A refusal naming `Retry-After` seconds may be sent again only after them (GitHub docs), even when the
    /// hourly reset is later and points remain; an empty primary limit keeps its own later reset. Noted in
    /// the meter, so `resetAfterRefusal` gives this time.
    internal func noteRetryAfter(_ response: BoardHTTPResponse) {
        guard let seconds = response.headers["retry-after"].flatMap({ TimeInterval($0) }), seconds >= 0 else { return }
        var resetAt = (now().addingTimeInterval(seconds).timeIntervalSince1970).rounded(.up)
        if response.headers["x-ratelimit-remaining"] == "0",
           let primary = response.headers["x-ratelimit-reset"].flatMap({ TimeInterval($0) }) {
            resetAt = max(resetAt, primary)
        }
        var headers = ["x-ratelimit-remaining": "0", "x-ratelimit-reset": String(Int(resetAt))]
        headers["x-ratelimit-resource"] = response.headers["x-ratelimit-resource"]
        headers["x-ratelimit-limit"] = response.headers["x-ratelimit-limit"]
        rateLimits.record(BoardHTTPResponse(status: response.status, headers: headers))
    }
}
