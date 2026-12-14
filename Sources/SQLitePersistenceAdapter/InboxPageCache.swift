import Foundation
import InboxFeature

/// Inbox pages whose result does not depend on the query's clock, kept until the database changes.
/// Only filters without a snooze/time condition qualify; their `now` is ignored for the key.
/// Ceiling: a handful of recent queries, linear lookup; any commit by any connection clears them.
struct InboxPageCache {
    private var stamp: [Int64] = []
    private var entries: [(query: InboxQuery, page: InboxPage)] = []
    static let limit = 16

    static func isCacheable(_ query: InboxQuery) -> Bool {
        [.all, .ignored, .archived, .resolved].contains(query.filter)
    }

    mutating func page(for query: InboxQuery, stamp: [Int64]) -> InboxPage? {
        guard Self.isCacheable(query), !stamp.isEmpty, stamp == self.stamp else { return nil }
        let key = Self.key(query)
        return entries.first { $0.query == key }?.page
    }

    mutating func store(_ page: InboxPage, for query: InboxQuery, stamp: [Int64]) {
        guard Self.isCacheable(query), !stamp.isEmpty else { return }
        if stamp != self.stamp {
            self.stamp = stamp
            entries = []
        }
        entries = Array(([(Self.key(query), page)] + entries.filter { $0.query != Self.key(query) }).prefix(Self.limit))
    }

    private static func key(_ query: InboxQuery) -> InboxQuery {
        var key = query
        key.now = .distantPast
        return key
    }
}
