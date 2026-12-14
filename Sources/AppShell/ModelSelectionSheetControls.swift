import CodexAPI
import DesignSystem
import Foundation
import ModelFeature
import SwiftUI

extension ModelSelectionSheet {
    @ViewBuilder
    var accountPicker: some View {
        if !request.isExistingSession {
            Picker(String(localized: "Account", bundle: .main), selection: $selectedAccountID) {
                ForEach(providerAccounts, id: \.id) { account in
                    Text(account.name).tag(account.id)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedAccountID) {
                selectedModelID = ""
                selectedReasoning = ""
            }
        }
    }

    var footer: some View {
        HStack(spacing: CockpitSpacing.small) {
            if case .available = controller.state(for: selectedAccountID) {
                Button(String(localized: "Neu laden", bundle: .main)) {
                    Task {
                        await controller.load(accountID: selectedAccountID, forceRefresh: true)
                        applyInitialSelection()
                    }
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            Spacer()
            Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button(request.isExistingSession ? String(localized: "Modell wechseln", bundle: .main) : String(
                localized: "Session starten",
                bundle: .main,
            )) {
                guard let selection else { return }
                Task {
                    guard let directory = await resolvedWorkingDirectory() else { return }
                    let startMode = request.isExistingSession ? .standard : agentMode
                    submit(selectedAccountID, selection, permissions, memory, turnPolicy, directory, startMode)
                    dismiss()
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(CockpitSignalActionButtonStyle())
            .disabled(isSubmissionDisabled)
        }
    }

    var selection: ModelSelection? {
        guard case let .available(catalog) = controller.state(for: selectedAccountID),
              let model = catalog.visibleModels.first(where: { $0.id == selectedModelID }),
              model.reasoningOptions.contains(where: { $0.effort == selectedReasoning })
        else { return nil }
        return ModelSelection(model: model, reasoningEffort: selectedReasoning)
    }

    var isSubmissionDisabled: Bool {
        selection == nil
            || (!request.isExistingSession && !workingDirectoryIsValid)
            || isRegisteringExternalProject
            || (!request.isExistingSession
                && (!permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess)
                    || (memory.crossesAccountBoundary(sessionAccountID: selectedAccountID)
                        && !acknowledgesCrossAccountUse)))
    }

    func applyInitialSelection() {
        guard case let .available(catalog) = controller.state(for: selectedAccountID),
              let resolution = ModelSelectionResolver.resolve(
                  requestedModel: request.session.model,
                  requestedReasoning: request.session.reasoning,
                  in: catalog,
              ).selection
        else { return }
        selectedModelID = resolution.model.id
        selectedReasoning = resolution.reasoningEffort
    }

    func resetReasoning(for models: [CodexModelOption]) {
        guard let model = models.first(where: { $0.id == selectedModelID }) else {
            selectedReasoning = ""
            return
        }
        let efforts = model.reasoningOptions.map(\.effort)
        selectedReasoning = efforts.contains(model.defaultReasoningEffort)
            ? model.defaultReasoningEffort
            : efforts.first ?? ""
    }
}
