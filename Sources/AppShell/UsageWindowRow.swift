import DesignSystem
import Foundation
import SwiftUI
import UsageFeature

struct UsageWindowRow: View {
    let title: String
    let window: UsageWindow

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            HStack {
                Text(title)
                Spacer()
                Text("\(percent(window.usedPercent)) verbraucht")
            }
            .font(.caption)
            .foregroundStyle(CockpitSignal.secondary)
            bar
                .accessibilityElement()
                .accessibilityLabel("\(title), \(percent(window.usedPercent)) verbraucht")
                .accessibilityValue("\(percent(window.remainingPercent)) übrig")
            HStack {
                Text("\(percent(window.remainingPercent)) übrig").font(.callout.weight(.medium))
                Spacer()
                if let reset = window.resetsAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        if reset > context.date {
                            HStack(spacing: 3) {
                                Text("Reset \(UsageResetFormatter.clock(reset)) · in")
                                Text(reset, style: .relative)
                            }
                        } else {
                            Text("Reset erreicht · Aktualisierung ausstehend")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
                } else {
                    Text(String(localized: "Reset nicht gemeldet", bundle: .main)).font(.caption)
                        .foregroundStyle(CockpitSignal.secondary)
                }
            }
        }
    }

    /// A 6-pt Signal bar on `trackOff`: enough left in done, tight in working, used up in actionText.
    private var bar: some View {
        GeometryReader { proxy in
            Capsule().fill(CockpitSignal.trackOff)
                .overlay(alignment: .leading) {
                    Capsule().fill(level)
                        .frame(width: proxy.size.width * min(max(window.usedPercent, 0), 100) / 100)
                }
        }
        .frame(height: 6)
    }

    private var level: Color {
        if window.usedPercent >= 90 {
            return CockpitSignal.actionText
        }
        if window.usedPercent >= 75 {
            return CockpitSignal.working
        }
        return CockpitSignal.done
    }

    private func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0 ... 1))) + " %"
    }
}
