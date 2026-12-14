import CoreDomain
import Foundation
import Observation

/// The subscription end the user keeps by hand ("läuft ab am", e.g. for Free or OpenCode): no provider
/// reports it and billing pages are never fetched. It is a day; the subscription ends after that day.
enum AccountSubscriptionExpiry {
    /// From seven days before the end the card warns.
    static let warningDays = 7

    enum State: Equatable {
        case none
        case active(end: Date)
        case endingSoon(end: Date, daysLeft: Int)
        case ended(end: Date)
    }

    static func state(_ end: Date?, now: Date, calendar: Calendar = .current) -> State {
        guard let end else { return .none }
        let today = calendar.startOfDay(for: now)
        let lastDay = calendar.startOfDay(for: end)
        let daysLeft = calendar.dateComponents([.day], from: today, to: lastDay).day ?? 0
        if daysLeft < 0 {
            return .ended(end: lastDay)
        }
        return daysLeft <= warningDays ? .endingSoon(end: lastDay, daysLeft: daysLeft) : .active(end: lastDay)
    }
}

/// Stores the hand-kept ends per account in the user defaults, beside the other account settings.
/// A calendar day ("2026-12-31"), never an instant: a time-zone change keeps the day the user chose.
@MainActor
@Observable
final class AccountSubscriptionExpiryStore {
    static let storageKey = "cockpit.accounts.subscription-ends"
    static let shared = AccountSubscriptionExpiryStore()

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var days: [String: String]

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        days = defaults.dictionary(forKey: Self.storageKey) as? [String: String] ?? [:]
    }

    /// The stored day's start in `calendar`; nil when none is kept or the entry is unreadable.
    func end(for id: AccountID, calendar: Calendar = .current) -> Date? {
        days[Self.key(id)].flatMap { Self.date($0, calendar: calendar) }
    }

    /// Sets the day `day` falls on in `calendar`, or removes it with nil.
    func set(_ day: Date?, for id: AccountID, calendar: Calendar = .current) {
        days[Self.key(id)] = day.map { Self.text($0, calendar: calendar) }
        defaults.set(days, forKey: Self.storageKey)
    }

    /// Always Gregorian in `calendar`'s time zone, so another system calendar still writes an ISO day.
    private static func gregorian(_ calendar: Calendar) -> Calendar {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian
    }

    static func text(_ day: Date, calendar: Calendar) -> String {
        let parts = gregorian(calendar).dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func date(_ text: String, calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return gregorian(calendar).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private static func key(_ id: AccountID) -> String {
        id.rawValue.uuidString.lowercased()
    }
}
