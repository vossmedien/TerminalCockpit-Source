import CoreDomain
import DesignSystem
import SwiftUI

/// The subscription-end badge as a button: a popover sets the day or removes it. The day is kept by
/// hand because no provider reports it and billing pages are never fetched.
struct AccountSubscriptionExpiryEditor: View {
    let accountID: AccountID
    let state: AccountSubscriptionExpiry.State
    var store = AccountSubscriptionExpiryStore.shared
    @State private var editing = false
    @State private var day = Date()

    var body: some View {
        Button {
            day = store.end(for: accountID) ?? Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
            editing = true
        } label: {
            AccountSubscriptionExpiryBadge(state: state)
        }
        .buttonStyle(CockpitIconButtonStyle())
        .help(String(localized: "Abo-Ende von Hand pflegen; sieben Tage vorher warnt die Karte.", bundle: .main))
        .accessibilityLabel(AccountPlanCapsuleText.subscription(state)
            ?? String(localized: "Abo-Ende eintragen", bundle: .main))
        .accessibilityHint(String(localized: "Öffnet das Datum des Abo-Endes.", bundle: .main))
        .accessibilityIdentifier("accounts.card.subscription")
        .popover(isPresented: $editing, arrowEdge: .bottom) { editor }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Text(String(localized: "Abo läuft ab am", bundle: .main)).font(.cockpitSignal(.headline))
            DatePicker(
                String(localized: "Abo läuft ab am", bundle: .main), selection: $day, displayedComponents: .date,
            )
            .datePickerStyle(.graphical).labelsHidden()
            Text(String(localized: "Von Hand gepflegt; die Karte warnt sieben Tage vorher.", bundle: .main))
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            HStack {
                if store.end(for: accountID) != nil {
                    Button(String(localized: "Entfernen", bundle: .main), role: .destructive) {
                        store.set(nil, for: accountID); editing = false
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
                Spacer()
                Button(String(localized: "Sichern", bundle: .main)) {
                    store.set(day, for: accountID); editing = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .accessibilityIdentifier("accounts.card.subscription.save")
            }
        }
        .padding(CockpitSpacing.large)
        .frame(width: 300)
    }
}
