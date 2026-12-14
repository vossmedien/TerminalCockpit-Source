import SwiftUI

struct APIAccountCard: View {
    let title: String
    let credentials: [ProviderKeyEntry]
    let budgets: [ProviderBudgetAccountEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "key.fill").font(.headline)
            ForEach(credentials) { entry in APIAccountCredentialEditor(entry: entry) }
            ForEach(budgets) { entry in
                Divider()
                ProviderBudgetAccountRow(entry: entry)
            }
        }
        .accountCard()
    }
}

/// Routing only; the primary window supplies its existing account-dialog action.
@MainActor
enum CockpitAPIAccountNavigation {
    static var ownerID: String?
    static var openAccounts: (() -> Void)?
}
