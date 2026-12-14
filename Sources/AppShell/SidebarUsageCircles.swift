import DesignSystem
import Foundation
import SwiftUI

/// The same account inventory and binding quota window as the expanded footer, in fixed-size
/// rings; credit accounts show their amount. Native Codex credits use a separate outer ring
/// against their highest known balance.
struct SidebarUsageCircles: View {
    let lines: [SidebarUsageLine]
    let isCompact: Bool

    var body: some View {
        if isCompact {
            VStack(spacing: 4) {
                indicators
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    indicators
                }
                .padding(.vertical, 1)
            }
            .frame(height: 28)
        }
    }

    private var indicators: some View {
        ForEach(lines) { line in
            SidebarUsageCircle(line: line)
        }
    }
}

struct SidebarUsageCircle: View {
    let line: SidebarUsageLine
    var size: CGFloat = 26
    private var reserve: String? {
        CockpitAccountWorkReserve.shared.blocked[line.row.id]
    }

    /// The binding window, the same share the expanded line and failover use.
    private var remaining: Double? {
        line.fraction
    }

    private var credits: CodexCreditRingReference.Presentation? {
        line.creditRing(at: presentationDate)
    }

    private var presentationDate: Date {
        // Reuse the bridge's clock invalidation, but assess newly arrived snapshots at real now.
        _ = CockpitUsageBridge.shared.observedAt
        return Date()
    }

    private var quotaInset: CGFloat {
        credits == nil ? 1 : 4
    }

    var body: some View {
        indicator
            .overlay(alignment: .bottomTrailing) {
                if reserve != nil {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 7)).foregroundStyle(CockpitSignal.working)
                        .background(CockpitSignal.surface, in: Circle())
                        .accessibilityHidden(true)
                }
            }
            .frame(width: size, height: size)
            .fixedSize()
            .help(description)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(line.name)
            .accessibilityValue(description)
    }

    private var indicator: some View {
        ZStack {
            if let credits {
                creditIndicator(credits)
            }
            Circle().stroke(CockpitSignal.trackOff, lineWidth: 2)
                .padding(quotaInset)
            if let remaining, !line.isCredit {
                let fraction = max(0, min(1, remaining))
                Circle().trim(from: 0, to: fraction)
                    .stroke(
                        reserve == nil ? line.tint : CockpitSignal.working,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round),
                    )
                    .rotationEffect(.degrees(-90))
                    .padding(quotaInset)
                Text("\(Int((fraction * 100).rounded()))")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(CockpitSignal.paper)
            } else if let amount = line.row.state.snapshot?.creditBalance?.amounts.first {
                // Credit accounts show their whole amount; the tooltip keeps the cents and currency.
                Text(amount.total.formatted(.number.precision(.fractionLength(0))))
                    .font(.system(size: 8).monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
                    .minimumScaleFactor(0.6).lineLimit(1).padding(.horizontal, 3)
            } else {
                Image(systemName: line.isCredit ? "creditcard" : "minus")
                    .font(.system(size: 10)).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .frame(width: size, height: size)
    }

    private func creditIndicator(_ credits: CodexCreditRingReference.Presentation) -> some View {
        let dash: [CGFloat] = credits.state == .loading ? [1, 2] : credits.isStale ? [3, 2] : []
        return ZStack {
            Circle().stroke(CockpitSignal.trackOff, style: StrokeStyle(lineWidth: 1.5, dash: dash))
            if let fraction = credits.fraction {
                Circle().trim(from: 0, to: fraction)
                    .stroke(
                        CockpitSignal.info.opacity(credits.isStale ? 0.45 : 1),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dash),
                    )
                    .rotationEffect(.degrees(-90))
            } else if credits.state == .unlimited {
                Image(systemName: "infinity").font(.system(size: 6, weight: .semibold))
                    .foregroundStyle(credits.isStale ? CockpitSignal.secondary : CockpitSignal.info)
                    .padding(.horizontal, 1).background(CockpitSignal.surface, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(0.75)
        .accessibilityHidden(true)
    }

    private var description: String {
        ([
            "\(line.name): \(line.value)",
            line.note(at: presentationDate),
            credits.map(line.creditRingNote),
            reserve,
        ]
        .compactMap(\.self)).joined(separator: "\n")
    }
}
