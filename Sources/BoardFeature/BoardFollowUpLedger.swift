import Foundation

/// The follow-ups the Cockpit tracks, by key; kept over restarts. A started or vanished ticket leaves it.
public struct BoardFollowUpLedger: Codable, Equatable, Sendable {
    public private(set) var entries: [String: BoardFollowUp] = [:]
    /// Keys ever added, newest last (at most `seenLimit`): a report delivered again after its step was created,
    /// started or let go adds nothing.
    public private(set) var seen: [String] = []
    static let seenLimit = 500

    public init() {}

    /// Adds a step once; a repeated report changes nothing. Returns whether it was new.
    @discardableResult
    public mutating func add(_ followUp: BoardFollowUp) -> Bool {
        guard entries[followUp.key] == nil, !seen.contains(followUp.key) else { return false }
        entries[followUp.key] = followUp
        remember([followUp.key])
        return true
    }

    /// The stored ledger after a pass that ran on `self` from a copy taken at `snapshot` (its keys): steps another
    /// writer added meanwhile are kept, as are the keys it saw.
    public func merged(into stored: BoardFollowUpLedger, snapshot: Set<String>) -> BoardFollowUpLedger {
        var result = self
        for entry in stored.entries.values where !snapshot.contains(entry.key) && result.entries[entry.key] == nil {
            result.entries[entry.key] = entry
        }
        result.remember(stored.seen)
        return result
    }

    private mutating func remember(_ keys: [String]) {
        for key in keys where !seen.contains(key) {
            seen.append(key)
        }
        if seen.count > Self.seenLimit {
            seen.removeFirst(seen.count - Self.seenLimit)
        }
    }

    public mutating func update(_ followUp: BoardFollowUp) {
        entries[followUp.key] = followUp
    }

    public mutating func remove(_ key: String) {
        entries[key] = nil
    }

    /// Oldest first, so the earliest report's steps are created and started first.
    public var ordered: [BoardFollowUp] {
        entries.values.sorted { ($0.createdAt, $0.key) < ($1.createdAt, $1.key) }
    }
}
