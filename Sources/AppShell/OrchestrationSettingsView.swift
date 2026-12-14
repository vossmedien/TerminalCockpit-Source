import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import ModelFeature
import OpenCodeAdapter
import OrchestrationFeature
import PersistenceAPI
import SwiftUI

struct OrchestrationSettingsView: View {
    let controller: OrchestrationController
    let accounts: [CodexAccountDescriptor]
    let quotaAccounts: [CodexAccountDescriptor]
    let modelCatalog: ModelCatalogController
    let projects: [PersistedProject]
    @Environment(\.dismiss) private var dismiss
    @State private var draft = OrchestrationSettings()
    @State private var claudeAccountID: AccountID?
    @State private var openCodeModels: [RuntimeModelChoice] = []
    /// The account the OpenCode coordinator runs in: the first signed-in one, read off the main actor.
    @State private var openCodeAccount: AccountID?

    var body: some View {
        Form {
            coordinatorSection
            OrchestrationWorkModeSection(draft: $draft)
            OrchestrationSpendingSection(draft: $draft, projects: projects)
            OrchestrationAcceptanceSection()
            Section(String(localized: "Richtlinien", bundle: .main)) {
                TextEditor(text: $draft.policy.text).frame(minHeight: 80).cockpitSignalTextField()
                    .accessibilityLabel(String(
                        localized: "Prioritäten, Abhängigkeiten und zulässige Eingriffe",
                        bundle: .main,
                    ))
                Text(String(
                    localized: "Zum Beispiel: „Embexa hat Vorrang. Keine Käufe, keine Veröffentlichungen ohne mich.“",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                DisclosureGroup(String(localized: "Erweitert", bundle: .main)) {
                    TextField(
                        String(localized: "Tokenbudget des Orchestrators (optional)", bundle: .main),
                        value: $draft.tokenBudget, format: .number,
                    )
                    Text(String(
                        localized: "Arbeitsreserven werden pro Account in der Accountverwaltung eingestellt.",
                        bundle: .main,
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Spacer()
                Button(String(localized: "Übernehmen", bundle: .main), action: apply)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(draft.enabled && !coordinatorAccountIsSet)
                    .accessibilityIdentifier("orchestration.settings.apply")
                Button(String(localized: "Schließen", bundle: .main)) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .accessibilityIdentifier("orchestration.settings.close")
            }
            .padding(12).frame(maxWidth: .infinity).background(CockpitSignal.ink)
        }
        .task {
            draft = controller.state.settings
            // Only an explicit choice; saving must not freeze the automatic quota ranking.
            claudeAccountID = ClaudeCoordinatorAccount.explicitAccount?.id
        }
        .task(id: draft.orchestratorAccountID) {
            if let accountID = draft.orchestratorAccountID {
                await modelCatalog.load(accountID: accountID)
            }
        }
        .task(id: usesClaude ? claudeAccountID : nil) {
            if usesClaude, let claudeAccountID {
                await modelCatalog.load(accountID: claudeAccountID)
            }
        }
        .task(id: usesOpenCode) {
            guard usesOpenCode else { return }
            await loadOpenCodeModels()
        }
    }

    private var usesClaude: Bool {
        draft.modelStrategy.selection?.effectiveProvider == .claudeCode
    }

    private var coordinatorSection: some View {
        Section(String(localized: "Orchestrator", bundle: .main)) {
            Toggle(String(localized: "Orchestrierung aktiv", bundle: .main), isOn: $draft.enabled)
            modelControls
            if usesClaude {
                OrchestrationClaudeAccountPicker(selection: $claudeAccountID)
            } else if usesOpenCode {
                Text(openCodeAccountHint)
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker(
                    String(localized: "Codex-Account des Orchestrators", bundle: .main),
                    selection: $draft.orchestratorAccountID,
                ) {
                    Text(String(localized: "Account wählen", bundle: .main)).tag(AccountID?.none)
                    ForEach(accounts, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                }
            }
        }
    }

    /// Claude Code runs locally and needs no Codex account; the controller still expects one to
    /// scope its bookkeeping, so the first available account is used silently.
    private func apply() {
        Task {
            if usesClaude, draft.orchestratorAccountID == nil {
                draft.orchestratorAccountID = accounts.first?.id
            }
            if usesOpenCode, draft.orchestratorAccountID == nil {
                // The OpenCode evaluator ignores this account; the setting still needs a value.
                draft.orchestratorAccountID = accounts.first?.id
            }
            if usesClaude, let claudeAccountID {
                ClaudeCoordinatorAccount.selected = claudeAccountID
            }
            if draft.orchestratorAccountID != controller.state.settings.orchestratorAccountID {
                draft.orchestratorThreadID = nil
            }
            await controller.updateSettings(draft)
        }
    }

    @ViewBuilder
    private var modelControls: some View {
        Picker(String(localized: "Läuft über", bundle: .main), selection: providerBinding) {
            Text(verbatim: "Claude Code").tag(OrchestrationCoordinatorProvider.claudeCode)
            Text(verbatim: "Codex").tag(OrchestrationCoordinatorProvider.codex)
            Text(verbatim: "OpenCode").tag(OrchestrationCoordinatorProvider.openCode)
        }
        if draft.modelStrategy.selection?.effectiveProvider == .claudeCode {
            ClaudeCoordinatorModelControls(strategy: $draft.modelStrategy, models: claudeModels)
        } else if usesOpenCode {
            openCodeModelControls
        } else {
            codexModelControls
        }
    }

    @ViewBuilder
    private var codexModelControls: some View {
        if let accountID = draft.orchestratorAccountID,
           case .available = modelCatalog.state(for: accountID) {
            let models = codexModels(accountID)
            Picker(String(localized: "Modell", bundle: .main), selection: modelBinding) {
                Text(String(localized: "Codex-Standard", bundle: .main)).tag("")
                ForEach(models) { Text($0.title).tag($0.id) }
            }
            if let selected = draft.modelStrategy.selection,
               let model = models.first(where: { $0.id == selected.model }) {
                Picker("Reasoning", selection: effortBinding) {
                    Text(String(localized: "Codex-Standard", bundle: .main)).tag("")
                    ForEach(model.efforts, id: \.self) { Text($0).tag($0) }
                }
            }
        } else {
            Text(String(localized: "Wähle einen verfügbaren Account, um seinen Modellkatalog zu laden.", bundle: .main))
                .foregroundStyle(.secondary)
        }
    }

    /// The chosen Claude account's catalog, or the offline list, plus the configured model when neither lists it.
    private var claudeModels: [RuntimeModelChoice] {
        let live = claudeAccountID.map { RuntimeProviderCatalog.models(from: modelCatalog.state(for: $0)) } ?? []
        return RuntimeProviderCatalog.withCurrent(
            live.isEmpty ? ClaudeModelCatalog.fallbackChoices : live,
            current: claudeSelectionBinding.wrappedValue.model, efforts: ClaudeCoordinatorModelControls.efforts,
        )
    }

    private func codexModels(_ accountID: AccountID) -> [RuntimeModelChoice] {
        let selected = draft.modelStrategy.selection
        return RuntimeProviderCatalog.withCurrent(
            RuntimeProviderCatalog.models(from: modelCatalog.state(for: accountID)),
            current: selected?.model, efforts: selected?.reasoningEffort.map { [$0] } ?? [],
        )
    }

    private var providerBinding: Binding<OrchestrationCoordinatorProvider> {
        Binding(get: { draft.modelStrategy.selection?.effectiveProvider ?? .codex }, set: { provider in
            guard provider != (draft.modelStrategy.selection?.effectiveProvider ?? .codex) else { return }
            draft.orchestratorThreadID = nil
            switch provider {
            case .claudeCode:
                draft.modelStrategy = ClaudeCoordinatorModelControls.defaultStrategy
            case .openCode:
                draft.modelStrategy = .init(selection: .init(
                    model: openCodeModels.first?.id ?? "opencode/deepseek-v4.1-flash-free",
                    provider: .openCode,
                ))
            case .codex:
                draft.modelStrategy = .init()
            }
        })
    }

    private var claudeSelectionBinding: Binding<OrchestrationModelSelection> {
        Binding(
            get: { draft.modelStrategy.selection ?? ClaudeCoordinatorModelControls.defaultSelection },
            set: { draft.modelStrategy.selection = $0 },
        )
    }

    private var modelBinding: Binding<String> {
        Binding(get: { draft.modelStrategy.selection?.model ?? "" }, set: { value in
            draft.modelStrategy.selection = value.isEmpty ? nil : .init(model: value)
        })
    }

    private var effortBinding: Binding<String> {
        Binding(get: { draft.modelStrategy.selection?.reasoningEffort ?? "" }, set: { value in
            draft.modelStrategy.selection?.reasoningEffort = value.isEmpty ? nil : value
        })
    }
}

extension OrchestrationSettingsView {
    private var usesOpenCode: Bool {
        draft.modelStrategy.selection?.effectiveProvider == .openCode
    }

    /// OpenCode needs its installed CLI and a signed-in account of its own, not a Codex account.
    private var coordinatorAccountIsSet: Bool {
        if usesOpenCode {
            return OpenCodeSessionSupport.isInstalled && openCodeAccount != nil
        }
        return usesClaude ? claudeAccountID != nil : draft.orchestratorAccountID != nil
    }

    private var openCodeAccountHint: String {
        guard let alias = openCodeAccount.map({ OpenCodeSessionSupport.alias(of: $0) }) else {
            return String(localized: "Kein angemeldetes OpenCode-Konto (Accounts → OpenCode).", bundle: .main)
        }
        return String(localized: "OpenCode läuft im ersten angemeldeten Konto „\(alias)“.", bundle: .main)
    }

    private func loadOpenCodeModels() async {
        // The coordinator runs in the first signed-in OpenCode account; its own home and the shared
        // allowlist decide which models it reports (review 3: no `~` and no unfiltered environment).
        let account = await Task.detached(priority: .userInitiated) { OpenCodeCoordinatorProfile.accountID() }.value
        openCodeAccount = account
        var live: [OpenCodeLiveModel] = []
        if let account {
            live = await OpenCodeSessionSupport.modelCatalog(for: account).models()
        }
        openCodeModels = live.map { model in
            let plan = model.providerPrefix == "opencode-go"
                ? String(localized: "Go", bundle: .main)
                : String(localized: "Zen/Kontingent", bundle: .main)
            return RuntimeModelChoice(
                id: model.qualifiedID, title: "\(model.displayName) · \(plan)", efforts: [], defaultEffort: nil,
            )
        }
        if usesOpenCode, draft.modelStrategy.selection?.model.isEmpty != false, let first = openCodeModels.first {
            draft.modelStrategy.selection = .init(model: first.id, provider: .openCode)
        }
    }

    /// The installed CLI's live models, free and Go plan; the login lives in the Cockpit profile.
    @ViewBuilder
    private var openCodeModelControls: some View {
        if openCodeModels.isEmpty {
            Text(String(
                localized: "Keine OpenCode-Modelle gefunden. CLI prüfen und unter Konten → OpenCode anmelden.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        } else {
            Picker(String(localized: "Modell", bundle: .main), selection: openCodeModelBinding) {
                ForEach(openCodeModels) { Text($0.title).tag($0.id) }
            }
        }
    }

    /// Keeps the OpenCode provider when the model changes; the plain binding would fall back to Codex.
    private var openCodeModelBinding: Binding<String> {
        Binding(
            get: { draft.modelStrategy.selection?.model ?? openCodeModels.first?.id ?? "" },
            set: { value in
                draft.modelStrategy.selection = .init(
                    model: value, reasoningEffort: draft.modelStrategy.selection?.reasoningEffort,
                    provider: .openCode,
                )
            },
        )
    }
}
