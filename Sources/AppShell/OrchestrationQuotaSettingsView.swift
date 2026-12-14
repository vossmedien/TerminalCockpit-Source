import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

struct OrchestrationQuotaSettingsView: View {
    let accounts: [CodexAccountDescriptor]
    @Binding var reserves: [OrchestrationAccountReserve]?
    let statuses: [AccountID: OrchestrationQuotaStatus]
    let canRefresh: Bool
    let refresh: () async -> Void
    @State private var isRefreshing = false

    var body: some View {
        if accounts.isEmpty {
            Text(String(localized: "Keine Codex-Accounts verfügbar.", bundle: .main))
                .foregroundStyle(.secondary)
        } else {
            ForEach(accounts, id: \.id) { account in
                accountControls(account)
            }
            explanation
            HStack {
                Spacer()
                Button {
                    Task { await refreshStatuses() }
                } label: {
                    if isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(
                            String(localized: "Kontingente aktualisieren", bundle: .main),
                            systemImage: "arrow.clockwise",
                        )
                    }
                }
                .disabled(isRefreshing || !canRefresh)
                .accessibilityLabel(String(localized: "Kontingente aktualisieren", bundle: .main))
            }
        }
    }

    private func accountControls(_ account: CodexAccountDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(account.name, isOn: enabledBinding(account.id))
                .accessibilityLabel(String(localized: "Kontingentreserve für \(account.name)", bundle: .main))
            if let reserve = reserve(for: account.id) {
                Stepper(
                    String(localized: "Mindestens \(reserve.remainingPercent) % verbleibend", bundle: .main),
                    value: thresholdBinding(account.id),
                    in: 0 ... 100,
                )
                .accessibilityLabel(String(localized: "Reservegrenze für \(account.name)", bundle: .main))
                quotaStatus(for: reserve)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func quotaStatus(for reserve: OrchestrationAccountReserve) -> some View {
        if let status = statuses[reserve.accountID] {
            switch status {
            case let .available(snapshot):
                let blocked = !status.permits(reserve)
                Label(
                    blocked
                        ? String(localized: "Automatische Arbeit gesperrt", bundle: .main)
                        : String(localized: "Reserve verfügbar", bundle: .main),
                    systemImage: blocked ? "pause.circle.fill" : "checkmark.circle.fill",
                )
                .foregroundStyle(blocked ? CockpitSignal.workingText : CockpitSignal.doneText)
                Text(availableDetails(snapshot))
                    .font(.caption).foregroundStyle(.secondary)
            case let .unavailable(message):
                Label(
                    String(localized: "Automatische Arbeit gesperrt", bundle: .main),
                    systemImage: "pause.circle.fill",
                )
                .foregroundStyle(CockpitSignal.workingText)
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } else {
            Text(String(localized: "Noch kein Kontingentstatus geladen.", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var explanation: some View {
        Text(String(
            localized: """
            Gilt für ausgewählte, verbundene Sitzungen dieses Accounts. An der Grenze stoppen neue automatische \
            Turns und die Fortsetzung ihrer nativen Goals. Ein bereits laufender Turn kann die Reserve \
            unterschreiten. Der Reserveschutz bleibt auch bei pausierter Orchestrierung aktiv. Eigenständige \
            fremde Terminals sind nicht erfasst. Die Wiederaufnahme erfolgt bewusst und manuell; Accounts werden \
            nicht automatisch gewechselt. Änderungen werden mit „Einstellungen übernehmen“ gespeichert.
            """,
            bundle: .main,
        ))
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func availableDetails(_ snapshot: OrchestrationQuotaSnapshot) -> String {
        let remaining = snapshot.remainingPercent.formatted(.number.precision(.fractionLength(0 ... 1)))
        let freshness = Date() < snapshot.staleAt
            ? String(
                localized: "Stand \(snapshot.fetchedAt.formatted(date: .omitted, time: .shortened))",
                bundle: .main,
            )
            : String(
                localized: "Veraltet seit \(snapshot.staleAt.formatted(date: .omitted, time: .shortened))",
                bundle: .main,
            )
        guard let reset = snapshot.resetsAt else {
            return String(localized: "\(remaining) % verbleibend · \(freshness) · Reset unbekannt", bundle: .main)
        }
        let resetText = reset.formatted(date: .abbreviated, time: .shortened)
        return String(
            localized: "\(remaining) % verbleibend · \(freshness) · Reset \(resetText)",
            bundle: .main,
        )
    }

    private func reserve(for accountID: AccountID) -> OrchestrationAccountReserve? {
        reserves?.first { $0.accountID == accountID }
    }

    private func enabledBinding(_ accountID: AccountID) -> Binding<Bool> {
        Binding(get: { reserve(for: accountID) != nil }, set: { isEnabled in
            if isEnabled, reserve(for: accountID) == nil {
                reserves = (reserves ?? []) + [.init(accountID: accountID)]
            } else if !isEnabled {
                let remaining = (reserves ?? []).filter { $0.accountID != accountID }
                reserves = remaining.isEmpty ? nil : remaining
            }
        })
    }

    private func thresholdBinding(_ accountID: AccountID) -> Binding<Int> {
        Binding(get: { reserve(for: accountID)?.remainingPercent ?? 20 }, set: { value in
            guard let index = reserves?.firstIndex(where: { $0.accountID == accountID }) else { return }
            reserves?[index].remainingPercent = value
        })
    }

    @MainActor
    private func refreshStatuses() async {
        isRefreshing = true
        await refresh()
        isRefreshing = false
    }
}
