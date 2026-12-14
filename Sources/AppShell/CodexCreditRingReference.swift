import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import UsageFeature

/// Display history only: native availability and work reserves never depend on this balance.
@MainActor
@Observable
final class CodexCreditRingReference {
    static let shared = CodexCreditRingReference()
    static let storageKey = "cockpit.codex-credit-ring.highest-known"

    enum State: Equatable {
        case fresh, stale, loading, missing, invalid, unlimited
    }

    struct Presentation: Equatable {
        let state: State
        let nativeBalance: String?
        let referenceBalance: String?
        let fraction: Double?
        let isStale: Bool
    }

    @ObservationIgnored private let defaults: UserDefaults
    private var highest: [String: String]

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        highest = (defaults.dictionary(forKey: Self.storageKey)?.compactMapValues { $0 as? String } ?? [:]).filter {
            UUID(uuidString: $0.key) != nil && Self.decimal($0.value) != nil
        }
    }

    /// Called by the existing usage bridge on native row changes, never by a View's body.
    func record(_ rows: [UsageAccountRow], at now: Date) {
        var updated = highest
        for row in rows {
            guard Self.isFresh(row, at: now), let credits = row.state.snapshot?.codexCredits,
                  !credits.unlimited, let raw = credits.balance,
                  let balance = Self.decimal(raw) else { continue }
            let key = row.id.rawValue.uuidString
            if updated[key].flatMap(Self.decimal).map({ balance > $0 }) ?? true {
                updated[key] = raw
            }
        }
        guard highest != updated else { return }
        defaults.set(updated, forKey: Self.storageKey)
        highest = updated
    }

    func presentation(for row: UsageAccountRow, at now: Date) -> Presentation? {
        let stored = highest[row.id.rawValue.uuidString]
        // A real zero is retained as history, but never used as a ratio's denominator.
        let reference = stored.flatMap { Self.decimal($0).map { $0 > 0 } == true ? $0 : nil }
        let snapshot = row.state.snapshot
        let credits = snapshot?.account.id == row.id ? snapshot?.codexCredits : nil
        guard credits != nil || stored != nil else { return nil }
        if case .loading = row.state {
            return .init(
                state: .loading,
                nativeBalance: nil,
                referenceBalance: reference,
                fraction: nil,
                isStale: false,
            )
        }
        let isStale = snapshot != nil && !Self.isFresh(row, at: now)
        guard let credits else {
            return .init(
                state: .missing,
                nativeBalance: nil,
                referenceBalance: reference,
                fraction: nil,
                isStale: isStale,
            )
        }
        if credits.unlimited {
            return .init(
                state: .unlimited,
                nativeBalance: nil,
                referenceBalance: reference,
                fraction: nil,
                isStale: isStale,
            )
        }
        return numericPresentation(credits.balance, reference: reference, isStale: isStale)
    }

    private func numericPresentation(_ raw: String?, reference: String?, isStale: Bool) -> Presentation {
        guard let raw, !raw.isEmpty else {
            return .init(
                state: .missing,
                nativeBalance: nil,
                referenceBalance: reference,
                fraction: nil,
                isStale: isStale,
            )
        }
        guard let balance = Self.decimal(raw) else {
            return .init(
                state: .invalid,
                nativeBalance: raw,
                referenceBalance: reference,
                fraction: nil,
                isStale: isStale,
            )
        }
        let fraction = reference.flatMap(Self.decimal).map {
            // Only the drawing uses Double; dividing Decimals first could underflow for a tiny ratio.
            NSDecimalNumber(decimal: min(balance, $0)).doubleValue / NSDecimalNumber(decimal: $0).doubleValue
        }
        return .init(
            state: isStale ? .stale : .fresh,
            nativeBalance: raw,
            referenceBalance: reference,
            fraction: fraction,
            isStale: isStale,
        )
    }

    private static func isFresh(_ row: UsageAccountRow, at now: Date) -> Bool {
        guard case let .fresh(snapshot) = row.state else { return false }
        return snapshot.account.id == row.id && now.timeIntervalSince1970.isFinite
            && snapshot.fetchedAt.timeIntervalSince1970.isFinite && snapshot.staleAt.timeIntervalSince1970.isFinite
            && snapshot.fetchedAt <= now && snapshot.isFresh(at: now)
    }

    /// Full, exact ASCII Decimal parsing: no partial numbers, locale guesses or silent rounding.
    static func decimal(_ raw: String) -> Decimal? {
        guard raw.utf8.count <= 256,
              raw.range(
                  of: #"^\+?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#,
                  options: .regularExpression,
              ) == raw.startIndex ..< raw.endIndex,
              var value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, value >= 0,
              NSDecimalString(&value, Locale(identifier: "en_US_POSIX")) == normalized(raw) else { return nil }
        return value
    }

    private static func normalized(_ raw: String) -> String? {
        let scientific = raw.split(whereSeparator: { $0 == "e" || $0 == "E" })
        let exponent = scientific.count == 2 ? Int(scientific[1]) : 0
        guard let exponent, (-256 ... 256).contains(exponent) else { return nil }
        let mantissa = scientific[0].hasPrefix("+") ? scientific[0].dropFirst() : scientific[0]
        let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
        let digits = parts.joined()
        let position = parts[0].count + exponent
        let plain: String = if position <= 0 {
            "0." + String(repeating: "0", count: -position) + digits
        } else if position >= digits.count {
            digits + String(repeating: "0", count: position - digits.count)
        } else {
            String(digits.prefix(position)) + "." + digits.dropFirst(position)
        }
        return normalizedPlain(plain)
    }

    private static func normalizedPlain(_ raw: String) -> String {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        let integer = parts[0].drop(while: { $0 == "0" })
        let fraction = parts.count == 2
            ? String(parts[1]).replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression) : ""
        return (integer.isEmpty ? "0" : String(integer)) + (fraction.isEmpty ? "" : "." + fraction)
    }
}
