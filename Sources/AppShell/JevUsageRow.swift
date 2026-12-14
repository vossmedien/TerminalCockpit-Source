import CoreDomain
import DesignSystem
import SwiftUI

/// Jev's cost in the usage overview: today's verdicts and spend, and per site over the kept history.
struct JevUsageRow: View {
    let jev: CockpitJev

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            Text(String(
                localized: "Jev: \(jev.callsToday) Urteile heute, \(Self.dollars(jev.costToday))",
                bundle: .main,
            ))
            .font(.headline)
            ForEach(DecisionSite.allCases, id: \.self) { site in
                if let stats = jev.evaluation.sites[site] {
                    HStack(spacing: CockpitSpacing.small) {
                        Text(CockpitJev.siteTitle(site))
                        Spacer()
                        Text(String(localized: "\(stats.calls) Urteile", bundle: .main))
                            .foregroundStyle(CockpitSignal.secondary)
                        Text(Self.dollars(stats.costUSD)).monospacedDigit().foregroundStyle(CockpitSignal.secondary)
                    }
                    .font(.caption)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func dollars(_ value: Double) -> String {
        value.formatted(.currency(code: "USD").precision(.fractionLength(4)))
    }
}
