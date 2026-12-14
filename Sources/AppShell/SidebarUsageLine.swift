import DesignSystem
import Foundation
import SwiftUI
import UsageFeature

/// One account in the sidebar's quota list. Its number is the binding window by the shared rule
/// (`UsageQuota`), the same one reserves, failover and allocation compare against; the other
/// window is shown beside it, never added to it.
struct SidebarUsageLine: Identifiable {
    let row: UsageAccountRow
    let now: Date
    /// Short label for the minimized grid, unique within the list.
    var shortName: String

    init(row: UsageAccountRow, now: Date = Date(), shortName: String? = nil) {
        self.row = row
        self.now = now
        self.shortName = shortName ?? row.account.alias
    }

    var id: String {
        row.id.rawValue.uuidString
    }

    var name: String {
        row.account.alias
    }

    /// The plan's windows that still apply, binding first.
    var windows: [UsageWindow] {
        row.state.snapshot?.quotaWindows(at: now) ?? []
    }

    var binding: UsageWindow? {
        windows.first
    }

    /// The next window, shown secondary.
    var other: UsageWindow? {
        windows.dropFirst().first
    }

    /// Binding share as 0…1 for bars and rings.
    var fraction: Double? {
        binding.map { Double(UsageQuota.wholePercent($0.remainingPercent)) / 100 }
    }

    var isCredit: Bool {
        row.state.snapshot?.creditBalance != nil
    }

    /// A provider in use whose balance only its console shows.
    var isUnqueryable: Bool {
        row.state.snapshot?.creditBalance?.isQueryable == false
    }

    var isStale: Bool {
        guard let snapshot = row.state.snapshot else { return false }
        return row.isExplicitlyStale || !snapshot.isFresh(at: now)
    }

    /// Windows were reported, but every one has reset since: the share is unknown until the next
    /// report, so no number is shown instead of an old one.
    var awaitsReport: Bool {
        guard let snapshot = row.state.snapshot else { return false }
        return windows.isEmpty && (snapshot.primary != nil || snapshot.secondary != nil)
    }

    var value: String {
        if isUnqueryable {
            return String(localized: "nicht abfragbar", bundle: .main)
        }
        if let balance = row.state.snapshot?.creditBalance, !balance.amounts.isEmpty {
            let amounts = balance.amounts.map { UsageCreditBalanceView.compact($0.total, currency: $0.currency) }
                .joined(separator: " · ")
            // Spent, not left: said so, so a month's costs never read as a balance.
            return balance.isSpend ? String(localized: "Monat \(amounts)", bundle: .main) : amounts
        }
        if let binding {
            return "\(UsageQuota.wholePercent(binding.remainingPercent)) %"
        }
        if awaitsReport {
            return String(localized: "unbekannt", bundle: .main)
        }
        switch row.state {
        case .loading: return "Lädt …"
        case .authRequired: return "Login nötig"
        case .unavailable: return "Nicht verfügbar"
        case .fresh, .stale: return "Nicht gemeldet"
        }
    }

    /// Short value for the minimized grid and rings.
    var compactValue: String {
        if isUnqueryable {
            // Same meaning as the expanded "nicht abfragbar"; "—" read like an error.
            return String(localized: "n. a.", bundle: .main)
        }
        if let amount = row.state.snapshot?.creditBalance?.amounts.first {
            return amount.total.formatted(.currency(code: amount.currency).precision(.fractionLength(2)))
                .replacingOccurrences(of: "\u{00a0}", with: "")
        }
        if let binding {
            return "\(UsageQuota.wholePercent(binding.remainingPercent)) %"
        }
        return "—"
    }

    var tint: Color {
        guard let fraction else { return CockpitSignal.secondary }
        return fraction < 0.15 ? CockpitSignal.action : fraction < 0.35 ? CockpitSignal.working : CockpitSignal.done
    }

    /// The same level as `tint` for text: readable on light surfaces (Signal text tones).
    var textTint: Color {
        guard let fraction else { return CockpitSignal.secondary }
        return fraction < 0.15 ? CockpitSignal.actionText
            : fraction < 0.35 ? CockpitSignal.workingText : CockpitSignal.doneText
    }

    static func windowName(_ window: UsageWindow) -> String {
        switch window.durationMinutes {
        case 300: String(localized: "5 Std.", bundle: .main)
        case 10080: String(localized: "Woche", bundle: .main)
        case 43200: String(localized: "Monat", bundle: .main)
        case let minutes?: String(localized: "\(minutes / 60) Std.", bundle: .main)
        case nil: String(localized: "Fenster", bundle: .main)
        }
    }

    /// "Woche · Reset Mo. 09:00" for the binding window, or why no number is shown.
    var caption: String? {
        if let binding {
            let name = Self.windowName(binding)
            let reset = binding.resetsAt.map {
                String(localized: "Reset \(UsageResetFormatter.clock($0))", bundle: .main)
            }
            // The binding window leads; the other one stands on the right (`secondaryText`).
            return [name, reset].compactMap(\.self).joined(separator: " · ")
        }
        if awaitsReport {
            return String(localized: "Zurückgesetzt · neuer Stand folgt", bundle: .main)
        }
        return nil
    }

    /// A model's own week ("Woche · Fable 5 % frei · Reset Mo. 09:00"), one line each, from the
    /// same windows the usage popover lists; an account without one gets no line at all.
    var modelWindowTexts: [String] {
        UsageModelWindows.applying(row.state.snapshot, at: now).map { UsageModelWindows.text($0) }
    }

    /// Accounts with a model window that still applies, for surfaces beyond the quota list
    /// (Agents/routing); accounts without one are left out instead of shown empty.
    static func modelWindowEntries(_ lines: [SidebarUsageLine]) -> [(id: String, name: String, texts: [String])] {
        lines.compactMap { line in
            let texts = line.modelWindowTexts
            return texts.isEmpty ? nil : (line.id, line.name, texts)
        }
    }

    /// The second window ("5 Std. 36 %") or, without one, the native Codex credits.
    var secondaryText: String? {
        if let other {
            return "\(Self.windowName(other)) \(UsageQuota.wholePercent(other.remainingPercent)) %"
        }
        guard let credits = row.state.snapshot?.codexCredits else { return nil }
        if credits.unlimited {
            return String(localized: "Credits ∞", bundle: .main)
        }
        guard let balance = credits.balance, let amount = Decimal(string: balance) else { return nil }
        return String(localized: "Credits \(amount.formatted(.number.precision(.fractionLength(0))))", bundle: .main)
    }

    @MainActor
    func creditRing(at now: Date) -> CodexCreditRingReference.Presentation? {
        CodexCreditRingReference.shared.presentation(for: row, at: now)
    }
}
