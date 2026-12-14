import DesignSystem
import Foundation
import SwiftUI
import UsageFeature

struct UsageAccountCard: View {
    let row: UsageAccountRow

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            HStack(spacing: CockpitSpacing.small) {
                Text(row.account.alias).font(.callout.weight(.semibold))
                Spacer()
                freshnessBadge.font(.caption)
            }
            AccountPlanCapsuleView(facts: .overview(row.account.id, usage: row.state.snapshot))
            content
        }
        .padding(14)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var content: some View {
        switch row.state {
        case .loading:
            HStack { AccountBusyIndicator(); Text(String(localized: "Quoten werden geladen …", bundle: .main)) }
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
        case let .fresh(snapshot), let .stale(snapshot):
            UsageSnapshotView(snapshot: snapshot, isStale: isStale)
        case let .unavailable(message):
            status(
                message,
                nextAction: row.state.recoveryNextAction ?? "Erneut aktualisieren.",
                symbol: "wifi.slash",
                color: CockpitSignal.secondary,
            )
        case let .authRequired(message):
            status(
                message,
                nextAction: row.state.recoveryNextAction ?? String(
                    localized: "Diesen Account erneut anmelden.",
                    bundle: .main,
                ),
                symbol: "person.crop.circle.badge.exclamationmark",
                color: CockpitSignal.actionText,
            )
        }
    }

    /// The card's state as quiet text: "Veraltet" is secondary with a clock, never orange (artboard
    /// `Werkzeuge`); only a needed login asks for action.
    @ViewBuilder
    private var freshnessBadge: some View {
        switch row.state {
        case .fresh where isStale, .stale:
            Label(String(localized: "Veraltet", bundle: .main), systemImage: "clock")
                .foregroundStyle(CockpitSignal.secondary)
        case .fresh:
            Text(String(localized: "Aktuell", bundle: .main)).foregroundStyle(CockpitSignal.secondary)
        case .authRequired:
            Label(String(localized: "Login nötig", bundle: .main), systemImage: "person.badge.key.fill")
                .foregroundStyle(CockpitSignal.actionText)
        case .unavailable:
            Label(String(localized: "Nicht verfügbar", bundle: .main), systemImage: "exclamationmark.triangle")
                .foregroundStyle(CockpitSignal.secondary)
        case .loading:
            Text(String(localized: "Lädt", bundle: .main)).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private var isStale: Bool {
        if case .stale = row.state {
            return true
        }
        return row.state.snapshot.map { !$0.isFresh(at: CockpitUsageBridge.shared.observedAt) } ?? false
    }

    private func status(
        _ message: String,
        nextAction: String,
        symbol: String,
        color: Color,
    ) -> some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            Label(message, systemImage: symbol)
                .font(.callout)
                .foregroundStyle(color)
            Text("Nächster Schritt: \(nextAction)")
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
