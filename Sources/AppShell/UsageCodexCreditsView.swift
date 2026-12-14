import CoreDomain
import DesignSystem
import SwiftUI

struct UsageCodexCreditsView: View {
    let credits: CodexUsageCredits
    let isStale: Bool
    let spendingBlocked: Bool
    let allowsExistingCredits: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Text(String(localized: "Vorhandene Codex-Credits", bundle: .main)).font(.callout.weight(.semibold))
            if credits.unlimited {
                Text(String(localized: "Unbegrenzt", bundle: .main))
            } else if let balance = credits.balance, !balance.isEmpty {
                Text(verbatim: balance).font(.title3.monospacedDigit())
            } else {
                Text(String(localized: "Credit-Betrag nicht gemeldet", bundle: .main))
            }
            if !isStale {
                if spendingBlocked {
                    Label(
                        String(localized: "Native Ausgabenbegrenzung erreicht", bundle: .main),
                        systemImage: "pause.circle",
                    )
                    .foregroundStyle(CockpitSignal.workingText)
                } else {
                    Label(
                        credits.permitsWork
                            ? String(localized: "Native Credits verfügbar", bundle: .main)
                            : String(localized: "Keine nativen Credits verfügbar", bundle: .main),
                        systemImage: credits.permitsWork ? "checkmark.circle" : "minus.circle",
                    )
                }
            }
            Text(allowsExistingCredits
                ? String(localized: "Credits-Nutzung für diesen Account freigegeben", bundle: .main)
                : String(localized: "Credits-Nutzung im Cockpit nicht freigegeben", bundle: .main))
                .foregroundStyle(CockpitSignal.secondary)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}
