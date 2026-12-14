import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

struct ProviderBudgetAccountsSection: View {
    @State private var expanded = true

    private var providerIDs: [String] {
        CockpitProviderKeys.entries.reduce(into: []) { ids, entry in
            if !ids.contains(entry.providerID) {
                ids.append(entry.providerID)
            }
        }
    }

    var body: some View {
        if !providerIDs.isEmpty || !CockpitProviderBudgetAccounts.entries.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(providerIDs, id: \.self) { providerID in
                        let entries = CockpitProviderKeys.entries.filter { $0.providerID == providerID }
                        APIAccountCard(
                            title: entries.first?.providerTitle ?? providerID,
                            credentials: entries,
                            budgets: CockpitProviderBudgetAccounts.entries.filter { budget in
                                entries.contains { $0.usageAccountID == budget.id }
                            },
                        )
                    }
                    ForEach(unattachedBudgets) { ProviderBudgetAccountRow(entry: $0) }
                }
            } label: {
                Label(String(localized: "API-Konten und Guthaben", bundle: .main), systemImage: "key.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 12)
        }
    }

    private var unattachedBudgets: [ProviderBudgetAccountEntry] {
        CockpitProviderBudgetAccounts.entries.filter { budget in
            !CockpitProviderKeys.entries.contains { $0.usageAccountID == budget.id }
        }
    }
}

struct ProviderBudgetAccountRow: View {
    let entry: ProviderBudgetAccountEntry
    @State private var amount = ""
    @State private var balance: OpenAIAPIManualBalance?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Aktuellen Restbetrag aus der Anbieter-Konsole übernehmen.", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
            Text(String(localized: "Manuell bestätigter Konsolenstand", bundle: .main)).font(.caption)
            HStack {
                TextField(String(localized: "Betrag", bundle: .main), text: $amount)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 140)
                    .accessibilityIdentifier("provider-budget.amount")
                Text(verbatim: "USD").foregroundStyle(.secondary)
                Button(String(localized: "Stand bestätigen", bundle: .main), action: confirm)
                    .disabled(amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("provider-budget.confirm")
                Spacer(minLength: 0)
            }
            if let balance {
                Text(String(
                    localized: "Bestätigt: \(balance.confirmedAt.formatted(date: .abbreviated, time: .shortened))",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
                Button(String(localized: "Eintrag entfernen", bundle: .main), action: clear)
                    .font(.caption).accessibilityIdentifier("provider-budget.clear")
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(CockpitSignal.actionText)
                    .accessibilityIdentifier("provider-budget.error")
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        balance = entry.balance()
        amount = balance.map { NSDecimalNumber(decimal: $0.amountUSD).stringValue } ?? ""
    }

    private func confirm() {
        do {
            balance = try entry.confirm(amount)
            errorMessage = nil
            reload()
        } catch {
            errorMessage = String(localized: "Bitte einen gültigen Betrag ab 0 USD eingeben.", bundle: .main)
        }
    }

    private func clear() {
        entry.clear()
        errorMessage = nil
        reload()
    }
}
