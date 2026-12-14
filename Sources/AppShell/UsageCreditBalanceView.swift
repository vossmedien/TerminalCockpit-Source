import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

struct UsageCreditBalanceView: View {
    let balance: AccountCreditBalance
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Text(title).font(.callout.weight(.semibold))
            if case let .manuallyConfirmed(at: confirmedAt) = balance.provenance {
                Text(String(
                    localized: "Bestätigt: \(confirmedAt.formatted(date: .abbreviated, time: .shortened))",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
            }
            if !balance.isQueryable {
                Text(String(
                    localized: """
                    Dieser Anbieter gibt sein Guthaben nicht per API heraus; den Stand zeigt seine Konsole.
                    """,
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
            }
            if !isStale, !balance.isAvailable, !balance.isSpend, balance.provenance == .providerReported {
                Label(
                    String(
                        localized: "Der Anbieter meldet kein ausreichendes Guthaben für API-Aufrufe.",
                        bundle: .main,
                    ),
                    systemImage: "exclamationmark.circle",
                )
                .font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
            ForEach(balance.amounts, id: \.currency) { amount in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: Self.formatted(amount.total, currency: amount.currency))
                        .font(.title3.monospacedDigit())
                    if balance.hasFundingBreakdown {
                        Text("Aufgeladen: \(Self.formatted(amount.toppedUp, currency: amount.currency))")
                        Text("Gutschriften: \(Self.formatted(amount.granted, currency: amount.currency))")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if balance.amounts.isEmpty, balance.isQueryable {
                Text(String(localized: "Der Anbieter hat keinen Guthabenbetrag gemeldet.", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if balance.isQueryable, !balance.isSpend {
                Text(String(localized: "Vorausbezahltes Guthaben · kein Kontingent-Reset", bundle: .main))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var title: String {
        if case .manuallyConfirmed = balance.provenance {
            return String(localized: "Manuell bestätigter API-Guthabenstand", bundle: .main)
        }
        return balance.isSpend
            ? String(localized: "API-Verbrauch im laufenden Monat", bundle: .main)
            : String(localized: "Verfügbares API-Guthaben", bundle: .main)
    }

    nonisolated static func formatted(_ value: Decimal, currency: String) -> String {
        value.formatted(.currency(code: currency).precision(.fractionLength(2 ... 6)))
    }

    /// Cents only, for the narrow sidebar line and tile badge; the overview keeps full precision.
    nonisolated static func compact(_ value: Decimal, currency: String) -> String {
        value.formatted(.currency(code: currency).precision(.fractionLength(2)))
    }
}
