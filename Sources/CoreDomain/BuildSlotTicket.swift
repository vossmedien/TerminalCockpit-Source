import Foundation

/// One waiting build/test/deploy job of a host (K1, SPAR-AC-6). The name carries arrival time and the
/// owning process, so helpers in different processes can queue without a daemon or a database.
public struct BuildSlotTicket: Equatable, Comparable, Sendable {
    public let millis: Int64
    public let processID: Int32
    public let token: String

    public init(millis: Int64, processID: Int32, token: String) {
        self.millis = millis
        self.processID = processID
        self.token = token
    }

    public var fileName: String {
        "\(millis)-\(processID)-\(token).wait"
    }

    /// Millis and pid are digits, the token is a short safe name; anything else is not a ticket.
    public static func parse(_ fileName: String) -> BuildSlotTicket? {
        guard fileName.hasSuffix(".wait") else { return nil }
        let parts = fileName.dropLast(".wait".count).split(separator: "-", maxSplits: 2)
        guard parts.count == 3, let millis = Int64(parts[0]), let pid = Int32(parts[1]),
              !parts[2].isEmpty, parts[2].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return .init(millis: millis, processID: pid, token: String(parts[2]))
    }

    /// Arrival order, then process, then token: a total order, so two helpers never disagree.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.millis, lhs.processID, lhs.token) < (rhs.millis, rhs.processID, rhs.token)
    }
}

/// Who may hold the host's one slot next: the oldest waiting job whose helper still exists. A job
/// whose process ended (crash, stop) never blocks the queue (K1, SPAR-AC-6).
public enum BuildSlotOrder {
    public static func next(_ tickets: [BuildSlotTicket], alive: (Int32) -> Bool) -> BuildSlotTicket? {
        tickets.filter { alive($0.processID) }.min()
    }

    /// The oldest living ticket that arrived strictly before `ticket`, or nil. A job that already
    /// holds the slot yields only to an earlier arrival: a later waiter never takes the slot from it,
    /// so H holding while A and B wait hands over to A and then B (K1, SPAR-AC-6).
    public static func olderThan(
        _ ticket: BuildSlotTicket, in tickets: [BuildSlotTicket], alive: (Int32) -> Bool,
    ) -> BuildSlotTicket? {
        next(tickets.filter { $0 < ticket }, alive: alive)
    }
}
