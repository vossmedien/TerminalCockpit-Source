import DesignSystem
import Foundation
import SwiftUI
import UsageFeature

enum UsageTileIndicatorPresentation {
    case labeled
    case iconOnly
}

struct UsageTileIndicator: View {
    let state: AccountUsageState?
    let presentation: UsageTileIndicatorPresentation

    init(
        state: AccountUsageState?,
        presentation: UsageTileIndicatorPresentation = .labeled,
    ) {
        self.state = state
        self.presentation = presentation
    }

    var body: some View {
        presentedContent
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var presentedContent: some View {
        if presentation == .iconOnly {
            content
                .labelStyle(.iconOnly)
                .fixedSize()
        } else {
            content
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case let .fresh(snapshot): value(snapshot, symbol: "gauge.with.dots.needle.50percent")
        case let .stale(snapshot): value(snapshot, symbol: "clock.badge.exclamationmark")
        case .authRequired: Label(String(localized: "Login", bundle: .main), systemImage: "person.badge.key")
            .accessibilityLabel(String(localized: "Anmeldung für Nutzung erforderlich", bundle: .main))
        case .unavailable: Label(
                String(localized: "Nutzung —", bundle: .main),
                systemImage: "gauge.with.dots.needle.0percent",
            )
            .accessibilityLabel(String(localized: "Nutzung nicht verfügbar", bundle: .main))
        case .loading:
            AccountBusyIndicator(size: 10)
                .accessibilityLabel(String(localized: "Nutzung wird geladen", bundle: .main))
        case nil: EmptyView()
        }
    }

    @ViewBuilder
    private func value(_ snapshot: AccountUsageSnapshot, symbol: String) -> some View {
        if let balance = snapshot.creditBalance {
            let amount = balance.amounts.count == 1 ? balance.amounts.first : nil
            Label(
                amount.map { UsageCreditBalanceView.compact($0.total, currency: $0.currency) }
                    ?? String(localized: "API-Guthaben", bundle: .main),
                systemImage: symbol,
            )
            .help("\(snapshot.account.alias) · \(snapshot.source)")
            .accessibilityLabel(String(localized: "API-Guthaben für \(snapshot.account.alias)", bundle: .main))
        } else {
            quotaValue(snapshot, symbol: symbol)
        }
    }

    private func quotaValue(_ snapshot: AccountUsageSnapshot, symbol: String) -> some View {
        // The binding window, not the first one: a used-up week must not read as a full 5-hour window.
        let remaining = snapshot.remainingPercent(at: Date()).map { Double(UsageQuota.wholePercent($0)) }
        return Label(
            remaining.map {
                String(
                    localized: "\($0.formatted(.number.precision(.fractionLength(0)))) % frei",
                    bundle: .main,
                )
            } ?? String(localized: "Nutzung —", bundle: .main),
            systemImage: symbol,
        )
        .help("\(snapshot.account.alias) · \(snapshot.source)")
        .accessibilityLabel(String(localized: "Nutzung für \(snapshot.account.alias)", bundle: .main))
        .accessibilityValue(remaining.map {
            String(
                localized: "\($0.formatted(.number.precision(.fractionLength(0)))) Prozent frei",
                bundle: .main,
            )
        } ?? String(localized: "Kein Quotenfenster gemeldet", bundle: .main))
    }
}
