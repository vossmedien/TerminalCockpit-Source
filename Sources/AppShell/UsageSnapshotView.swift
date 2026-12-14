import DesignSystem
import Foundation
import SessionInsightFeature
import SwiftUI
import UsageFeature

struct UsageSnapshotView: View {
    let snapshot: AccountUsageSnapshot
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            if let plan = snapshot.plan {
                Text(plan.localizedCapitalized).font(.caption).foregroundStyle(.secondary)
            }
            limitNotice
            if let balance = snapshot.creditBalance {
                UsageCreditBalanceView(balance: balance, isStale: isStale)
            } else {
                quotaWindows
            }
            if let credits = snapshot.codexCredits {
                UsageCodexCreditsView(
                    credits: credits, isStale: isStale, spendingBlocked: snapshot.spendControlReached == true,
                    allowsExistingCredits: CockpitAccountWorkReserve.shared.reserves[snapshot.account.id]?
                        .allowsExistingCredits == true,
                )
            }
            metadata
        }
    }

    @ViewBuilder
    private var limitNotice: some View {
        if !isStale, snapshot.hasReachedLimit {
            let creditsAvailable = snapshot.codexCredits?.permitsWork == true && snapshot.spendControlReached != true
            let message = creditsAvailable
                ? String(localized: "Inklusivkontingent erschöpft. Native Credits sind verfügbar.", bundle: .main)
                : String(
                    localized: "Nutzungslimit erreicht. Nächster Schritt: Reset abwarten oder die Session ",
                    bundle: .main,
                ) + String(localized: "kontrolliert an einen anderen Account übergeben.", bundle: .main)
            Label(message, systemImage: "gauge.with.dots.needle.100percent")
                .font(.caption)
                .foregroundStyle(CockpitSignal.actionText)
        }
    }

    private var quotaWindows: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            if let primary = snapshot.primary {
                UsageWindowRow(
                    title: windowTitle(primary, fallback: String(localized: "Primäres Fenster", bundle: .main)),
                    window: primary,
                )
            } else {
                missingWindow(String(localized: "Primäres Fenster nicht gemeldet", bundle: .main))
            }
            if let secondary = snapshot.secondary {
                UsageWindowRow(
                    title: windowTitle(secondary, fallback: String(localized: "Sekundäres Fenster", bundle: .main)),
                    window: secondary,
                )
            } else {
                missingWindow(String(localized: "Sekundäres Fenster nicht gemeldet", bundle: .main))
            }
            ForEach(UsageModelWindows.shown(snapshot, at: Date()), id: \.label) { extra in
                UsageWindowRow(title: extra.label, window: extra.window)
            }
        }
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Quelle: \(snapshot.source)")
            Text("Abgerufen: \(snapshot.fetchedAt.formatted(date: .omitted, time: .standard))")
            Text("Freshness-Grenze: \(snapshot.staleAt.formatted(date: .omitted, time: .standard))")
            if isStale {
                Text(String(
                    localized: "Diese Werte sind veraltet und werden nicht als live dargestellt.",
                    bundle: .main,
                ))
            }
        }
        .font(.caption2)
        .foregroundStyle(CockpitSignal.secondary)
    }

    private func missingWindow(_ title: String) -> some View {
        Label(title, systemImage: "minus.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func windowTitle(_ window: UsageWindow, fallback: String) -> String {
        guard let minutes = window.durationMinutes else { return fallback }
        if minutes % 1440 == 0 {
            return "\(minutes / 1440) Tage"
        }
        if minutes % 60 == 0 {
            return "\(minutes / 60) Std."
        }
        return "\(minutes) Min."
    }
}

/// A model's own quota windows (`countsAsPlanLimit == false`) as every usage surface shows them:
/// only while they apply, named as the provider reports them, never as the account's number.
enum UsageModelWindows {
    /// The model windows still applying at `now`, in the snapshot's order.
    static func applying(_ snapshot: AccountUsageSnapshot?, at now: Date) -> [LabeledUsageWindow] {
        (snapshot?.extraWindows ?? []).filter { !$0.countsAsPlanLimit && $0.window.applies(at: now) }
    }

    /// The extra windows a details view lists: plan-level extras as before, model windows only
    /// while they apply.
    static func shown(_ snapshot: AccountUsageSnapshot, at now: Date) -> [LabeledUsageWindow] {
        snapshot.extraWindows.filter { $0.countsAsPlanLimit || $0.window.applies(at: now) }
    }

    /// "Woche · <Modell> 2 % frei · Reset 10:00"; without `reset` the clock is left out.
    static func text(_ extra: LabeledUsageWindow, reset: Bool = true) -> String {
        let percent = UsageQuota.wholePercent(extra.window.remainingPercent)
        let remaining = String(localized: "\(extra.label) \(percent) % frei", bundle: .main)
        guard reset, let date = extra.window.resetsAt else { return remaining }
        return remaining + " · " + String(localized: "Reset \(UsageResetFormatter.clock(date))", bundle: .main)
    }
}
