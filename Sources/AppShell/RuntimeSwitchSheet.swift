import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SessionFeature
import SwiftUI

/// "Modell/Anbieter wechseln": one sheet for every provider. The user picks where the session
/// should run; what happens (model switch, thread transfer or handover) follows from it (ADR 0025).
struct RuntimeSwitchSheet: View {
    @Environment(\.dismiss) var dismiss
    let request: PendingSessionHandoff
    let loadModels: (AccountID) async -> [RuntimeModelChoice]
    let manageAccounts: () -> Void
    let loadPreview: (PendingSessionHandoff, SessionRuntimeTarget, RuntimeSwitchOptions) async throws
        -> RuntimeSwitchPreview
    let submit: (SessionRuntimeTarget, RuntimeSwitchOptions) -> Void
    @State var provider: RuntimeProviderID
    @State var accountID: AccountID
    @State var model: String
    @State var effort: String?
    @State var options = RuntimeSwitchOptions()
    @State var liveModels: [RuntimeModelChoice] = []
    @State var modelsAccountID: AccountID?
    @State var isLoadingModels = false
    @State var preview: RuntimeSwitchPreview?
    @State var previewOptions = RuntimeSwitchOptions()
    @State var isPreparingPreview = false
    /// When the current preview started; the sheet shows the elapsed wait instead of a silent spinner.
    @State var previewStartedAt: Date?
    @State var previewError: String?
    @State var previewTask: Task<Void, Never>?

    init(
        request: PendingSessionHandoff, loadModels: @escaping (AccountID) async -> [RuntimeModelChoice],
        manageAccounts: @escaping () -> Void,
        loadPreview: @escaping (PendingSessionHandoff, SessionRuntimeTarget, RuntimeSwitchOptions) async throws
            -> RuntimeSwitchPreview,
        submit: @escaping (SessionRuntimeTarget, RuntimeSwitchOptions) -> Void,
    ) {
        self.request = request
        self.loadModels = loadModels
        self.manageAccounts = manageAccounts
        self.loadPreview = loadPreview
        self.submit = submit
        let current = request.runtimeTarget
        _provider = State(initialValue: current.provider)
        _accountID = State(initialValue: current.accountID)
        _model = State(initialValue: current.model)
        _effort = State(initialValue: current.reasoningEffort)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if preview == nil, !providers.isEmpty {
                        runtimeCards
                    }
                    if let preview {
                        RuntimeSwitchPreviewView(
                            preview: preview, source: request.current,
                            targetAccount: entry?.accounts.first { $0.id == accountID }?.name ?? "",
                        )
                    } else if isPreparingPreview {
                        PreviewWaitStatus(
                            startedAt: previewStartedAt ?? Date(), waitsForSourceTurn: waitsForSourceTurn,
                            canSkipWaiting: waitsForSourceTurn, skip: resumeWithoutWaiting,
                        )
                        .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                    } else if providers.isEmpty {
                        Text(String(localized: "Es ist noch kein nutzbarer Account eingerichtet.", bundle: .main))
                            .foregroundStyle(CockpitSignal.secondary)
                    } else {
                        RuntimeTargetPicker(
                            providers: providers, provider: $provider, accountID: $accountID,
                            model: $model, effort: $effort, models: models, isLoadingModels: isLoadingModels,
                            currentAccountID: request.current.accountID, selectProvider: select(provider:),
                        )
                        consequence
                    }
                    if let previewError {
                        Label(previewError, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(CockpitSignal.actionText)
                            .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            if preview != nil || isPreparingPreview {
                previewFooter
            } else {
                footer
            }
        }
        .padding(20)
        .cockpitResizableSheet(
            minWidth: 480, idealWidth: preview == nil ? 580 : 680, minHeight: 400, idealHeight: 580,
        )
        .task(id: selectedAccount) { await refreshModels() }
        .onDisappear { previewTask?.cancel() }
    }

    /// A running source turn is what the preview waits for; the user can always stop waiting.
    var waitsForSourceTurn: Bool {
        request.sourceIsActive && previewOptions.policy == .waitForCompletion
    }

    var providers: [RuntimeProviderEntry] {
        let all = RuntimeProviderCatalog.entries(
            codexAccounts: request.targetAccounts, deepSeekAccountIDs: request.deepSeekAccountIDs,
            claudeAccounts: request.claudeAccounts,
        )
        // An OpenCode session keeps its provider for model/effort changes; another session cannot
        // move its native thread there. OpenCode work starts as a new session or delegation.
        return request.runtimeTarget.provider == .openCode ? all : all.filter(\.supportsThreadTransfer)
    }

    var entry: RuntimeProviderEntry? {
        providers.first { $0.id == provider }
    }

    var selectedAccount: RuntimeAccountChoice? {
        entry?.accounts.first { $0.id == accountID }
    }

    /// Only the chosen account's models: another account's list stays hidden while this one loads.
    var models: [RuntimeModelChoice] {
        !isLoadingModels && selectedAccount != nil && selectedAccount?.unavailableReason == nil
            && modelsAccountID == accountID ? liveModels : []
    }

    var target: SessionRuntimeTarget {
        SessionRuntimeTarget(provider: provider, accountID: accountID, model: model, reasoningEffort: effort)
    }

    var kind: RuntimeSwitchKind {
        RuntimeSwitchKind(from: request.runtimeTarget, to: target)
    }

    /// A new provider starts on its current, former or first account. The session's own provider
    /// keeps its model; another provider has none until its catalog has loaded, so a model of the
    /// previous provider never reaches it.
    func select(provider next: RuntimeProviderID) {
        guard let entry = providers.first(where: { $0.id == next }) else { return }
        let current = request.runtimeTarget
        let preferred = [current.accountID, request.originAccountID].compactMap(\.self)
        accountID = preferred.first { id in entry.accounts.contains { $0.id == id } } ?? entry.accounts[0].id
        model = next == current.provider ? current.model : ""
        effort = next == current.provider ? current.reasoningEffort : nil
    }

    /// The session's own model stays listed on its account even when the catalog lacks it; an
    /// empty catalog gives way to the provider's offline list. A load for an account the user has
    /// since left changes nothing.
    func refreshModels() async {
        let account = accountID
        let selectedProvider = provider
        modelsAccountID = nil
        liveModels = []
        guard selectedAccount != nil, selectedAccount?.unavailableReason == nil else {
            isLoadingModels = false
            return
        }
        isLoadingModels = true
        let loaded = await loadModels(account)
        guard !Task.isCancelled, account == accountID, selectedProvider == provider else { return }
        isLoadingModels = false
        guard selectedAccount != nil, selectedAccount?.unavailableReason == nil else { return }
        let current = request.runtimeTarget
        let isCurrentAccount = provider == current.provider && account == current.accountID
        liveModels = RuntimeProviderCatalog.withCurrent(
            entry?.choices(loaded) ?? loaded, current: isCurrentAccount ? current.model : nil,
            efforts: entry?.sessionEfforts ?? current.reasoningEffort.map { [$0] } ?? [],
        )
        modelsAccountID = account
        if !liveModels.contains(where: { $0.id == model }) {
            let first = liveModels.first { $0.isDefault } ?? liveModels.first
            model = first?.id ?? ""
            effort = first?.defaultEffort
        }
        if let choice = liveModels.first(where: { $0.id == model }),
           effort.map({ !choice.efforts.contains($0) }) ?? true {
            effort = choice.defaultEffort ?? choice.efforts.first
        }
    }
}

@MainActor
extension PendingSessionHandoff {
    var runtimeTarget: SessionRuntimeTarget {
        current.runtimeTarget(deepSeekAccountIDs: deepSeekAccountIDs)
    }
}

/// The session as the switch names it: tile title, with the thread title when they differ.
enum SessionHandoffSourceIdentity {
    static func resolve(workspaceTitle: String, threadTitle: String, threadLabel: String) -> String {
        let workspaceTitle = workspaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let threadTitle = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let threadLabel = threadLabel.trimmingCharacters(in: .whitespacesAndNewlines)

        if workspaceTitle.isEmpty {
            return threadTitle
        }
        if threadTitle.isEmpty || workspaceTitle == threadTitle {
            return workspaceTitle
        }
        return "\(workspaceTitle) (\(threadLabel): \(threadTitle))"
    }
}
