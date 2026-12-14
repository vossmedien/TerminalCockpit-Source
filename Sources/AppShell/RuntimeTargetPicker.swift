import CoreDomain
import DesignSystem
import SwiftUI

/// Provider, account, model and effort of a switch target; the same for one session and many.
struct RuntimeTargetPicker: View {
    let providers: [RuntimeProviderEntry]
    @Binding var provider: RuntimeProviderID
    @Binding var accountID: AccountID
    @Binding var model: String
    @Binding var effort: String?
    let models: [RuntimeModelChoice]
    let isLoadingModels: Bool
    var currentAccountID: AccountID?
    let selectProvider: (RuntimeProviderID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            providerPicker
            accountPicker
            modelPicker
            effortPicker
        }
    }

    var providerPicker: some View {
        Picker(String(localized: "Anbieter", bundle: .main), selection: Binding(
            get: { provider }, set: { next in provider = next; selectProvider(next) },
        )) {
            ForEach(providers) { Text($0.title).tag($0.id) }
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    var accountPicker: some View {
        let accounts = providers.first(where: { $0.id == provider })?.accounts ?? []
        let selected = accounts.first { $0.id == accountID }
        VStack(alignment: .leading, spacing: 6) {
            Picker(String(localized: "Account", bundle: .main), selection: $accountID) {
                if selected == nil {
                    Text(String(localized: "Account nicht verfügbar", bundle: .main)).tag(accountID)
                        .disabled(true)
                }
                ForEach(accounts) { account in
                    let name = account.id == currentAccountID
                        ? String(localized: "\(account.name) (aktuell)", bundle: .main) : account.name
                    Text(name + (account.unavailableReason.map { " · \($0)" } ?? ""))
                        .tag(account.id)
                        .disabled(account.unavailableReason != nil)
                }
            }
            .accessibilityIdentifier("handoff.target.account")
            if let reason = selected?.unavailableReason {
                Text(reason).font(.caption).foregroundStyle(CockpitSignal.secondary)
            } else if selected == nil {
                Text(String(localized: "Wähle einen verfügbaren Account.", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    var modelPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Modell", bundle: .main)).font(.subheadline.weight(.semibold))
            if isLoadingModels, models.isEmpty {
                ProgressView()
            } else if models.isEmpty {
                Text(String(localized: "Für diesen Account ist kein Modellkatalog verfügbar.", bundle: .main))
                    .font(.callout).foregroundStyle(CockpitSignal.secondary)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(models) { choice in
                    Button {
                        model = choice.id
                        if let effort, choice.efforts.contains(effort) {
                            return
                        }
                        effort = choice.defaultEffort ?? choice.efforts.first
                    } label: {
                        HStack {
                            Image(systemName: model == choice.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(model == choice.id ? CockpitSignal.paper : CockpitSignal.secondary)
                            Text(choice.title).font(.callout.weight(.medium)).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .cockpitSignalSelection(model == choice.id)
                        .contentShape(.rect)
                    }
                    .buttonStyle(CockpitRowButtonStyle(showsHover: model != choice.id))
                    .background(CockpitSignal.surface, in: .rect(cornerRadius: CockpitSignal.rowRadius))
                    .accessibilityAddTraits(model == choice.id ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    var effortPicker: some View {
        let efforts = models.first { $0.id == model }?.efforts ?? []
        if !efforts.isEmpty {
            Picker(String(localized: "Denktiefe", bundle: .main), selection: Binding(
                get: { effort ?? efforts[0] }, set: { effort = $0 },
            )) {
                ForEach(efforts, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}
