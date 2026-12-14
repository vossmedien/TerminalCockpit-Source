import CoreDomain
import SwiftUI

/// The added Claude subscription account the Claude coordinator runs on; API profiles are not offered.
struct OrchestrationClaudeAccountPicker: View {
    @Binding var selection: AccountID?

    var body: some View {
        let accounts = ClaudeAccountsController.shared.accounts.filter { !$0.isAPI }
        if accounts.isEmpty {
            Text(String(
                localized: "Kein Claude-Konto hinzugefügt. Unter Accounts ein Claude-Konto hinzufügen und anmelden.",
                bundle: .main,
            ))
            .font(.callout).foregroundStyle(.orange)
        } else {
            Picker(String(localized: "Claude-Konto des Orchestrators", bundle: .main), selection: $selection) {
                Text(String(localized: "Konto wählen", bundle: .main)).tag(AccountID?.none)
                ForEach(accounts) { Text($0.alias).tag(Optional($0.id)) }
            }
        }
    }
}
