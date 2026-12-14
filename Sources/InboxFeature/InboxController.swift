import AutomationDomain
import Foundation
import Observation

@MainActor
@Observable
public final class InboxController {
    public private(set) var items: [InboxItem] = []
    public private(set) var hasMore = false
    public private(set) var isLoading = false
    public private(set) var error: String?
    public private(set) var loadedQuery: InboxQuery?
    public private(set) var loadedAt: Date?
    public var isUpdating: Bool {
        activeMutations > 0
    }

    private var activeMutations = 0
    public private(set) var contentChangeID = UUID()
    public private(set) var batchMessage: String?
    public var query = InboxQuery()
    @ObservationIgnored public var dispositionDidChange: @MainActor (InboxDisposition) -> Void = { _ in }
    @ObservationIgnored private let persistence: any InboxPersistence
    @ObservationIgnored private var refreshID = UUID()

    public init(persistence: any InboxPersistence) {
        self.persistence = persistence
    }

    public func refresh(now: Date = Date()) async {
        let request = UUID()
        refreshID = request
        isLoading = true
        var current = query
        current.now = now
        do {
            let page = try await persistence.inboxPage(current)
            guard refreshID == request else { return }
            items = page.items
            hasMore = page.hasMore
            loadedQuery = current
            loadedAt = now
            contentChangeID = UUID()
            error = nil
        } catch {
            guard refreshID == request else { return }
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    public func setVisibility(
        _ visibility: InboxDisposition.Visibility, for item: InboxItem, now: Date = Date(),
    ) async {
        await update(item, now: now) {
            // A deliberate restore wins over automatic hygiene from then on.
            if visibility == .normal, $0.visibility != .normal {
                $0.restoredAt = now
            }
            $0.visibility = visibility
            $0.snoozedUntil = nil
        }
    }

    public func markRead(_ item: InboxItem, now: Date = Date()) async {
        await update(item, now: now) { $0.readAt = now }
    }

    public func markUnread(_ item: InboxItem, now: Date = Date()) async {
        await update(item, now: now) { $0.readAt = nil }
    }

    public enum PageAction: Sendable { case markRead, archiveResolved }

    public var canUpdateLoadedPage: Bool {
        guard let loadedQuery, !isLoading, !isUpdating, error == nil else { return false }
        var requested = query
        requested.now = loadedQuery.now
        return requested == loadedQuery
    }

    public func pageActionCount(_ action: PageAction) -> Int {
        pageItems(for: action).count
    }

    /// Capture this page once. CAS protects each event; stop at the first failure and report partial progress.
    /// The page is capped at 200; this is deliberately not a transaction across the whole history.
    @discardableResult
    public func updateLoadedPage(_ action: PageAction, now: Date = Date()) async -> Bool {
        guard canUpdateLoadedPage else { return false }
        let captured = pageItems(for: action)
        guard !captured.isEmpty else { return true }
        activeMutations += 1
        batchMessage = nil
        defer { activeMutations -= 1 }
        var accepted = 0
        var failure: String?
        for item in captured {
            do {
                try Task.checkCancellation()
                let next = try pageDisposition(for: item, action: action, now: now)
                try await persistDisposition(
                    next,
                    expectedRevision: item.disposition.revision,
                    expectedEventRevision: item.event.revision,
                )
                accepted += 1
            } catch { failure = error.localizedDescription; break }
        }
        await refresh(now: now)
        batchMessage = "\(accepted) von \(captured.count) Mitteilungen dieser Seite bestätigt."
        if let failure {
            error = failure
        }
        return failure == nil
    }

    private func pageDisposition(for item: InboxItem, action: PageAction, now: Date) throws -> InboxDisposition {
        var next = item.disposition
        guard next.revision < Int.max else { throw AutomationStoreError.invalidInput("Ungültige Revision.") }
        switch action {
        case .markRead: next.readAt = now
        case .archiveResolved: next.visibility = .archived; next.snoozedUntil = nil
        }
        next.updatedAt = now
        next.revision += 1
        return next
    }

    private func pageItems(for action: PageAction) -> [InboxItem] {
        items.filter { item in
            switch action {
            case .markRead: item.isUnread
            case .archiveResolved:
                [.resolved, .superseded].contains(item.event.status) && item.disposition.visibility != .archived
            }
        }
    }

    public func snooze(_ item: InboxItem, until: Date, now: Date = Date()) async {
        guard until > now else { return }
        await update(item, now: now) {
            $0.visibility = .normal
            $0.snoozedUntil = until
        }
    }

    /// Apply an externally captured view through the same persistence and attention callback as Mac UI.
    public func applyDisposition(
        _ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) async throws {
        try await persistDisposition(
            disposition,
            expectedRevision: expectedRevision,
            expectedEventRevision: expectedEventRevision,
            authorize: authorize,
        )
        await refresh(now: disposition.updatedAt)
    }

    private func persistDisposition(
        _ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) async throws {
        if let authorize {
            try await persistence.saveInboxDisposition(
                disposition, expectedRevision: expectedRevision, expectedEventRevision: expectedEventRevision,
                authorize: authorize,
            )
        } else {
            try await persistence.saveInboxDisposition(
                disposition, expectedRevision: expectedRevision, expectedEventRevision: expectedEventRevision,
            )
        }
        dispositionDidChange(disposition)
        contentChangeID = UUID()
    }

    public func item(id: String) async throws -> InboxItem? {
        try await persistence.inboxItem(id: id)
    }

    private func update(
        _ item: InboxItem, now: Date, change: (inout InboxDisposition) -> Void,
    ) async {
        guard item.disposition.revision < Int.max else {
            error = "Ungültige Revision."
            return
        }
        activeMutations += 1
        batchMessage = nil
        defer { activeMutations -= 1 }
        var disposition = item.disposition
        change(&disposition)
        disposition.updatedAt = now
        disposition.revision += 1
        do {
            try await applyDisposition(
                disposition, expectedRevision: item.disposition.revision, expectedEventRevision: item.event.revision,
            )
        } catch {
            self.error = error.localizedDescription
        }
    }
}
