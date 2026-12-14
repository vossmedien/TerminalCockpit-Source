import AntigravityAdapter
import CoreDomain
import DesignSystem
import SwiftUI

/// Account setup is separate from session-provider selection: OpenCode remains worker-only.
struct AccountProviderAddBar: View {
    @Binding var alias: String
    let addOpenAI: () -> Void
    let addDeepSeek: () -> Void
    let addXAI: () -> Void
    let addOpenCode: (String) -> Void
    let connectLocalCodex: (() -> Void)?
    let addClaude: (String) -> Void
    let connectLocalClaude: () -> Void
    let addAntigravity: (String) -> Void
    let connectLocalAntigravity: () -> Void
    @State private var provider = RuntimeProviderID.codex

    private static let providers: [RuntimeProviderID] = [
        .codex, .claude, .deepSeek, .xAI, .openCode, .antigravity,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(String(localized: "Anbieter", bundle: .main), selection: $provider) {
                ForEach(Self.providers, id: \.self) { id in
                    Text(RuntimeProviderDescriptor.resolved(id).pickerLabel).tag(id)
                }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
            HStack {
                if provider == .openCode {
                    TextField(String(localized: "Name des Kontos", bundle: .main), text: $alias)
                        .textFieldStyle(.roundedBorder).onSubmit(add)
                    Button(
                        String(localized: "Hinzufügen und anmelden", bundle: .main),
                        systemImage: "plus",
                        action: add,
                    )
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("accounts.opencode.add")
                } else if provider == .deepSeek || provider == .xAI {
                    Text(provider == .deepSeek
                        ? String(localized: "DeepSeek wird mit einem API-Schlüssel eingerichtet.", bundle: .main)
                        : String(localized: "xAI wird mit einem API-Schlüssel eingerichtet.", bundle: .main))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(
                        provider == .deepSeek
                            ? String(localized: "DeepSeek einrichten …", bundle: .main)
                            : String(localized: "xAI einrichten …", bundle: .main),
                        action: provider == .deepSeek ? addDeepSeek : addXAI,
                    )
                    .buttonStyle(CockpitSignalActionButtonStyle())
                } else {
                    TextField(String(localized: "Name des Accounts", bundle: .main), text: $alias)
                        .textFieldStyle(.roundedBorder).onSubmit(add)
                    Button(
                        String(localized: "Hinzufügen und anmelden", bundle: .main),
                        systemImage: "plus",
                        action: add,
                    )
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if provider == .codex, let connectLocalCodex {
                        Button(String(localized: "Lokales Codex verbinden", bundle: .main), action: connectLocalCodex)
                    }
                    if provider == .claude,
                       ClaudeAccountsController.shared.account(ClaudeSessionSupport.accountID) == nil {
                        Button(String(localized: "Lokales Claude verbinden", bundle: .main), action: connectLocalClaude)
                            .help(String(
                                localized: "Die bestehende Anmeldung in ~/.claude als Konto verwenden",
                                bundle: .main,
                            ))
                    }
                    if provider == .antigravity,
                       AntigravityAccountsController.shared.account(AntigravityAccountStore.localAccountID) == nil {
                        Button(
                            String(localized: "Lokales Antigravity verbinden", bundle: .main),
                            action: connectLocalAntigravity,
                        )
                        .help(String(
                            localized: "Die bestehende Anmeldung in ~/.gemini als Konto verwenden",
                            bundle: .main,
                        ))
                    }
                }
            }
        }
        .padding(16)
    }

    private func add() {
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        switch provider {
        case .codex:
            addOpenAI()
        case .claude:
            alias = ""
            addClaude(name)
        case .openCode:
            alias = ""
            addOpenCode(name)
        case .antigravity:
            alias = ""
            addAntigravity(name)
        default:
            break
        }
    }
}
