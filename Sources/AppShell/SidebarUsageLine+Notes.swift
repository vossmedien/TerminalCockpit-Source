import Foundation
import UsageFeature

/// Tooltip and accessibility detail of a quota line: every window on its own, with its reset.
extension SidebarUsageLine {
    @MainActor
    func creditRingNote(_ credits: CodexCreditRingReference.Presentation) -> String {
        let status = switch credits.state {
        case .fresh: ""
        case .stale: String(localized: "Credits-Stand veraltet", bundle: .main)
        case .loading: String(localized: "Credits werden geladen", bundle: .main)
        case .missing: String(localized: "Credit-Betrag nicht gemeldet", bundle: .main)
        case .invalid: String(localized: "Credit-Betrag nicht auswertbar", bundle: .main)
        case .unlimited: String(localized: "Unbegrenzt", bundle: .main)
        }
        let reference = credits.referenceBalance.map {
            String(localized: "Credits-Ring: höchster erfasster Bestand \($0)", bundle: .main)
        } ?? String(localized: "Credits-Ring: kein positiver Referenzbestand erfasst", bundle: .main)
        let stale = credits.isStale && credits.state != .stale
            ? String(localized: "Credits-Stand veraltet", bundle: .main) : ""
        return [status, stale, reference].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Native Codex credits have no currency unit and are separate from the included quota.
    private func codexCreditsNote(at now: Date) -> [String] {
        guard let snapshot = row.state.snapshot, let credits = snapshot.codexCredits else { return [] }
        let balance: String = if credits.unlimited {
            String(localized: "Unbegrenzt", bundle: .main)
        } else if let reported = credits.balance, !reported.isEmpty {
            reported
        } else {
            String(localized: "Credit-Betrag nicht gemeldet", bundle: .main)
        }
        var parts = [String(localized: "Codex-Credits: \(balance)", bundle: .main)]
        guard case .fresh = row.state, snapshot.fetchedAt <= now, snapshot.isFresh(at: now) else { return parts }
        if snapshot.spendControlReached == true {
            parts.append(String(localized: "Native Ausgabenbegrenzung erreicht", bundle: .main))
        } else {
            parts.append(credits.permitsWork
                ? String(localized: "Native Credits verfügbar", bundle: .main)
                : String(localized: "Keine nativen Credits verfügbar", bundle: .main))
        }
        return parts
    }

    func note(at now: Date) -> String? {
        guard let snapshot = row.state.snapshot else { return nil }
        var parts: [String] = []
        if !snapshot.isFresh(at: now) || row.isExplicitlyStale {
            parts.append("Stand veraltet")
        }
        parts.append(contentsOf: codexCreditsNote(at: now))
        // Each window separately: its own rest and reset. The value above is the binding one.
        for window in [snapshot.primary, snapshot.secondary].compactMap(\.self) {
            let label = switch window.durationMinutes {
            case 300: "5-Std.-Reset"
            case 10080: "Wochenreset"
            default: "Reset"
            }
            let rest = "\(Self.windowName(window)) \(UsageQuota.wholePercent(window.remainingPercent)) %"
            if let reset = window.resetsAt {
                parts.append(reset > now
                    ? "\(rest) · \(label): \(UsageResetFormatter.scheduled(reset))"
                    : "\(label): Aktualisierung ausstehend")
            } else {
                parts.append(window.usedPercent > 0 ? "\(rest) · \(label): keine Anbieterangabe" : rest)
            }
        }
        // A model's own week, e.g. "Woche · Fable: 97 % · Reset …"; the line's value stays the plan's.
        for extra in snapshot.extraWindows where extra.window.applies(at: now) {
            let remaining = "\(extra.label): \(UsageQuota.wholePercent(extra.window.remainingPercent)) %"
            let reset = extra.window.resetsAt.map(UsageResetFormatter.scheduled)
            parts.append(reset.map { "\(remaining) · Reset \($0)" } ?? remaining)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

extension UsageAccountRow {
    var isExplicitlyStale: Bool {
        if case .stale = state {
            return true
        }
        return false
    }
}
