import Foundation

/// ADR 0036: online guessing stays at one 10⁻⁶ chance per confirmed attempt. Three failed attempts
/// whose first and third lie less than ten minutes apart pause new attempts until ten minutes after
/// the third. Only the user's explicit "codes do not match" counts; expiry, closing without a shown
/// code and foreign channel messages do not, so a channel writer cannot lock pairing out by
/// answering or deleting messages. Holds only times; the composition persists it.
public struct CompanionPairingAttempts: Codable, Equatable, Sendable {
    public static let window: TimeInterval = 10 * 60
    public static let limit = 3
    public static let pause: TimeInterval = 10 * 60

    public private(set) var failures: [Date] = []

    public init() {}

    /// When the next attempt may start; nil when it may start now.
    public func blockedUntil(_ now: Date) -> Date? {
        let sorted = failures.sorted()
        guard sorted.count >= Self.limit else { return nil }
        let until = (0 ... sorted.count - Self.limit)
            .filter { sorted[$0 + Self.limit - 1].timeIntervalSince(sorted[$0]) < Self.window }
            .map { sorted[$0 + Self.limit - 1].addingTimeInterval(Self.pause) }
            .max()
        guard let until, until > now else { return nil }
        return until
    }

    public mutating func noteFailure(_ now: Date) {
        failures = failures.filter { now.timeIntervalSince($0) < Self.window + Self.pause } + [now]
    }

    public mutating func noteSuccess() {
        failures = []
    }
}
