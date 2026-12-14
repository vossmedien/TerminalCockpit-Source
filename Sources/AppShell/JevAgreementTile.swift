import Charts
import DesignSystem
import SwiftUI

/// Agreement with what happened over the kept week, as a small line and one figure.
struct JevAgreementTile: View {
    let agreement: JevAgreement

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Übereinstimmung 7 Tage").font(.callout).foregroundStyle(CockpitSignal.secondary)
            if let rate = agreement.rate {
                HStack(alignment: .center, spacing: 12) {
                    Chart(agreement.points) { point in
                        LineMark(x: .value("Tag", point.day, unit: .day), y: .value("Quote", point.rate))
                            .interpolationMethod(.monotone)
                        PointMark(x: .value("Tag", point.day, unit: .day), y: .value("Quote", point.rate))
                            .symbolSize(18)
                    }
                    .chartYScale(domain: 0 ... 1).chartXAxis(.hidden).chartYAxis(.hidden)
                    .foregroundStyle(CockpitSignal.doneText).frame(height: 36)
                    Text(rate.formatted(.percent.precision(.fractionLength(0))))
                        .font(.cockpitSignal(.title2)).foregroundStyle(CockpitSignal.paper).monospacedDigit()
                }
                Text("\(agreement.compared) Vergleiche").font(.caption).foregroundStyle(CockpitSignal.secondary)
            } else {
                Text("Noch kein Vergleich").font(.title3.weight(.medium)).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .jevTile()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(agreement.rate.map {
            "Übereinstimmung 7 Tage: \($0.formatted(.percent.precision(.fractionLength(0))))"
        } ?? "Übereinstimmung 7 Tage: noch kein Vergleich")
    }
}
