import AutomationDomain
import CoreDomain
import Foundation

extension CockpitInboxProjection {
    /// A positive account/thread change retires the old occurrence without claiming an answer, as does a
    /// session no open tile binds any more (closed or deleted): its questions waited on and came back to
    /// the iPhone with every start (13.10.2026). Runs when the bindings change, at start and on close.
    func supersedeReboundQuestions(
        _ bindings: [SessionID: CockpitInboxSessionBinding]?, isCurrent: @MainActor () -> Bool,
    ) async throws {
        guard let bindings, reconciledSessionBindings != bindings else { return }
        var stale: [InboxEvent] = []
        var offset = 0
        // Read every page before writes: changing updatedAt would reorder offset pagination.
        while true {
            guard isCurrent(), !Task.isCancelled else { return }
            let page = try await persistence.inboxPage(.init(filter: .all, kind: .question, offset: offset, limit: 200))
            guard isCurrent(), !Task.isCancelled else { return }
            stale += page.items.compactMap { item in
                let event = item.event
                guard event.status == .waiting, event.revision < Int.max,
                      let sessionID = event.source.sessionID else { return nil }
                guard let binding = bindings[sessionID] else { return event }
                return Self.sourceWasRebound(event.source, to: binding) ? event : nil
            }
            guard page.hasMore, !page.items.isEmpty else { break }
            offset += page.items.count
        }
        for var event in stale {
            guard isCurrent(), !Task.isCancelled else { return }
            let revision = event.revision
            event.status = .superseded
            event.updatedAt = Date()
            event.revision += 1
            try await persistence.upsertInboxEvent(event, expectedRevision: revision)
        }
        guard isCurrent(), !Task.isCancelled else { return }
        // Only completed reconciliation is cached; unchanged bindings need no history scan every five seconds.
        reconciledSessionBindings = bindings
    }

    private static func sourceWasRebound(_ source: InboxSource, to binding: CockpitInboxSessionBinding) -> Bool {
        if let accountID = source.accountID, accountID != binding.accountID {
            return true
        }
        guard let oldThread = source.threadID, !oldThread.isEmpty,
              let thread = binding.threadID, !thread.isEmpty else { return false }
        return oldThread != thread
    }
}
