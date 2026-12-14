import AutomationDomain
import CoreDomain
import Foundation

public struct InboxQuery: Equatable, Sendable {
    public enum SortOrder: Sendable { case sourceUpdated, lastChanged }
    /// `decisions` (default) shows only what needs the user: open questions and decisions, failures.
    public enum Filter: String, CaseIterable, Sendable {
        case decisions, attention, unread, all, ignored, snoozed, resolved, archived
    }

    public var filter: Filter
    public var search: String
    public var projectID: ProjectID?
    public var sessionID: SessionID?
    public var scheduleID: UUID?
    public var kind: InboxEvent.Kind?
    public var questionID: String?
    /// Only events in this source state, e.g. the waiting questions a pass looks for among thousands
    /// of settled ones (W4: every inbox pass decoded all of them, build 2011).
    public var status: InboxEvent.Status?
    public var offset: Int
    public var limit: Int
    public var now: Date
    public var sortOrder: SortOrder

    public init(
        filter: Filter = .decisions, search: String = "", projectID: ProjectID? = nil,
        sessionID: SessionID? = nil, scheduleID: UUID? = nil, kind: InboxEvent.Kind? = nil,
        questionID: String? = nil, status: InboxEvent.Status? = nil,
        offset: Int = 0, limit: Int = 100, now: Date = Date(), sortOrder: SortOrder = .sourceUpdated,
    ) {
        self.filter = filter
        self.search = search
        self.projectID = projectID
        self.sessionID = sessionID
        self.scheduleID = scheduleID
        self.kind = kind
        self.questionID = questionID
        self.status = status
        self.offset = max(0, offset)
        self.limit = min(200, max(1, limit))
        self.now = now
        self.sortOrder = sortOrder
    }
}

public struct InboxPage: Sendable {
    public let items: [InboxItem]
    public let hasMore: Bool

    public init(items: [InboxItem], hasMore: Bool) {
        self.items = items
        self.hasMore = hasMore
    }
}

public protocol InboxPersistence: Sendable {
    func inboxPage(_ query: InboxQuery) async throws -> InboxPage
    func inboxItem(id: String) async throws -> InboxItem?
    /// Same identity updates source state without clearing the user's disposition.
    func upsertInboxEvent(_ event: InboxEvent, expectedRevision: Int?) async throws
    func saveInboxDisposition(_ disposition: InboxDisposition, expectedRevision: Int) async throws
    /// Both versions are checked atomically; a stale remote view cannot change a newer source occurrence.
    func saveInboxDisposition(
        _ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int,
    ) async throws
    func saveInboxDisposition(
        _ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws
    /// Keep open, ignored, and unresolved-delivery entries regardless of the history cutoff.
    func pruneInbox(before: Date) async throws
    /// Plans `InboxHygiene` over the current entries and applies it atomically: archives and closes,
    /// never deletes. Idempotent; the first pass after an update is the one-time clean-up.
    func applyInboxHygiene(now: Date) async throws -> InboxHygieneReport
    func applyInboxHygiene(now: Date, context: InboxHygieneContext) async throws -> InboxHygieneReport
    /// Open entries `InboxExpiry` tracks whose source has not moved since `before`; a superset is fine.
    func inactivityCandidates(before: Date) async throws -> [InboxItem]
}

/// Implementations must validate inside their own execution context immediately before writing.
/// An adapter without this boundary cannot accept a remote authenticated mutation.
public enum InboxAuthorizationFailure: Error { case unavailable }

public extension InboxPersistence {
    func applyInboxHygiene(now: Date, context _: InboxHygieneContext) async throws -> InboxHygieneReport {
        try await applyInboxHygiene(now: now)
    }

    /// Portable fallback: pages every entry. Store adapters answer with an indexed query instead.
    func inactivityCandidates(before: Date) async throws -> [InboxItem] {
        var offset = 0
        var items: [InboxItem] = []
        while true {
            try Task.checkCancellation()
            let page = try await inboxPage(.init(filter: .all, offset: offset, limit: 200, now: before))
            items += page.items.filter {
                $0.event.isOpen && $0.event.updatedAt < before && InboxExpiry.tracksInactivity($0.event)
            }
            guard page.hasMore, !page.items.isEmpty else { return items }
            offset += page.items.count
        }
    }

    func saveInboxDisposition(
        _: InboxDisposition, expectedRevision _: Int, expectedEventRevision _: Int,
        authorize _: @escaping @Sendable () throws -> Void,
    ) async throws {
        throw InboxAuthorizationFailure.unavailable
    }
}
