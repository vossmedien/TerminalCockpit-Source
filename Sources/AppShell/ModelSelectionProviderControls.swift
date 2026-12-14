import CodexAPI
import CoreDomain
import DesignSystem
import SwiftUI

/// Which runtime a new session uses; OpenAI and DeepSeek run through Codex accounts.
enum SessionProvider: String, CaseIterable, Identifiable {
    case openAI
    case claude
    case googleAI
    case deepSeek
    case xAI

    var id: Self {
        self
    }

    var runtimeProvider: RuntimeProviderID {
        switch self {
        case .openAI: .codex
        case .claude: .claude
        case .googleAI: .antigravity
        case .deepSeek: .deepSeek
        case .xAI: .xAI
        }
    }

    var title: String {
        RuntimeProviderDescriptor.resolved(runtimeProvider).pickerLabel
    }
}

struct ClaudeSessionChoice {
    let accountID: AccountID
    let model: String
    let effort: String
    let permissions: SessionPermissionConfiguration
    let workingDirectory: String
    /// The new session opens in Claude's plan mode (`ClaudeSessionSupport.launchMode`).
    var startsInPlan = false
    /// Native agent mode chosen in the start sheet (`.standard`, `.plan`, `.teamwork`, `.goal`).
    var agentMode: NativeAgentMode = .standard
    /// A delegated worker, which starts with `ClaudeSessionSupport.workerAutoCompactWindow`.
    var isWorker = false
}

extension ModelSelectionSheet {
    var providerAccounts: [CodexAccountDescriptor] {
        request.availableAccounts.filter { account in
            switch provider {
            case .openAI:
                !request.deepSeekAccountIDs.contains(account.id) && !request.xAIAccountIDs.contains(account.id)
            case .deepSeek: request.deepSeekAccountIDs.contains(account.id)
            case .xAI: request.xAIAccountIDs.contains(account.id)
            case .claude, .googleAI: false
            }
        }
    }

    @ViewBuilder
    var providerPicker: some View {
        if !request.isExistingSession {
            Picker(String(localized: "Anbieter", bundle: .main), selection: $provider) {
                ForEach(availableProviders) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: provider) {
                if let first = providerAccounts.first,
                   !providerAccounts.contains(where: { $0.id == selectedAccountID }) {
                    selectedAccountID = first.id
                }
            }
        }
    }

    private var availableProviders: [SessionProvider] {
        SessionProvider.allCases.filter { provider in
            switch provider {
            case .openAI: request.availableAccounts.contains { !request.deepSeekAccountIDs.contains($0.id) }
            case .claude: submitClaude != nil
            case .googleAI: submitAntigravity != nil && !AntigravityAccountsController.shared.accounts.isEmpty
            case .deepSeek: !request.deepSeekAccountIDs.isEmpty
            case .xAI: !request.xAIAccountIDs.isEmpty
            }
        }
    }

    var claudeContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            let claudeAccounts = ClaudeAccountsController.shared.accounts
            if claudeAccounts.count > 1 {
                // A menu, not segments: several account aliases side by side demanded more width than
                // the sheet has and pushed the whole dialog out of its frame.
                Picker(String(localized: "Account", bundle: .main), selection: $claudeAccountID) {
                    ForEach(claudeAccounts) { Text($0.alias).tag($0.id) }
                }
                .pickerStyle(.menu)
            }
            Text(String(localized: "Modell", bundle: .main)).font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(claudeModels) { model in
                    let chosen = claudeModel == model.id
                    Button { claudeModel = model.id } label: {
                        HStack {
                            Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(chosen ? CockpitSignal.paper : CockpitSignal.secondary)
                            Text(model.title).font(.callout.weight(.medium)).foregroundStyle(CockpitSignal.paper)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(
                            chosen ? CockpitSignal.surfaceRaised : CockpitSignal.surface,
                            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
                        )
                        .overlay(RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                            .strokeBorder(chosen ? CockpitSignal.paper : CockpitSignal.stroke))
                        .contentShape(.rect)
                    }
                    .buttonStyle(CockpitRowButtonStyle(showsHover: false))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            Picker(String(localized: "Denktiefe", bundle: .main), selection: $claudeEffort) {
                ForEach(RuntimeProviderCatalog.claudeEfforts, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            if !isTaskFirst {
                agentModeControls
            }
            newSessionPermissionControls
            if let account = claudeAccounts.first(where: { $0.id == claudeAccountID }) {
                Label(
                    account.isolated
                        ? String(localized: "Nutzt \(account.alias) mit eigenem Konfigurationsordner.", bundle: .main)
                        : String(localized: "Nutzt die lokale Claude-Code-Anmeldung (~/.claude).", bundle: .main),
                    systemImage: "person.crop.circle.badge.checkmark",
                )
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            } else {
                Label(
                    String(
                        localized: "Kein Claude-Konto hinzugefügt. Unter Accounts ein Claude-Konto hinzufügen.",
                        bundle: .main,
                    ),
                    systemImage: "person.crop.circle.badge.exclamationmark",
                )
                .font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    /// The account's catalog, or the offline list while it loads; a chosen model stays listed.
    var claudeModels: [RuntimeModelChoice] {
        let live = RuntimeProviderCatalog.models(from: controller.state(for: claudeAccountID))
        return RuntimeProviderCatalog.withCurrent(
            live.isEmpty ? ClaudeModelCatalog.fallbackChoices : live, current: claudeModel,
            efforts: RuntimeProviderCatalog.claudeEfforts,
        )
    }

    var claudeFooter: some View {
        HStack(spacing: CockpitSpacing.small) {
            Spacer()
            Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button(String(localized: "Claude-Session starten", bundle: .main)) {
                Task {
                    guard let directory = await resolvedWorkingDirectory() else { return }
                    submitClaude?(.init(
                        accountID: claudeAccountID, model: claudeModel, effort: claudeEffort, permissions: permissions,
                        workingDirectory: directory, startsInPlan: agentMode == .plan, agentMode: agentMode,
                    ))
                    dismiss()
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(CockpitSignalActionButtonStyle())
            .disabled(!workingDirectoryIsValid || !permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess)
                || ClaudeAccountsController.shared.account(claudeAccountID) == nil)
        }
    }
}
