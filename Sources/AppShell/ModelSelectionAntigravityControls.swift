import AntigravityAdapter
import CoreDomain
import DesignSystem
import SwiftUI

extension ModelSelectionSheet {
    var antigravityContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            let accounts = AntigravityAccountsController.shared.accounts
            if accounts.count > 1 {
                Picker(String(localized: "Account", bundle: .main), selection: $antigravityAccountID) {
                    ForEach(accounts) { Text($0.alias).tag($0.id) }
                }
                .pickerStyle(.menu)
            }
            Text(String(localized: "Modell", bundle: .main)).font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(antigravityModels) { model in
                    let chosen = antigravityModel == model.id
                    Button { antigravityModel = model.id } label: {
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
            Picker(String(localized: "Denktiefe", bundle: .main), selection: $antigravityEffort) {
                ForEach(AntigravityLaunchPlanner.efforts, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            if !isTaskFirst {
                agentModeControls
            }
            newSessionPermissionControls
            if let account = accounts.first(where: { $0.id == antigravityAccountID }) {
                Label(
                    account.isolated
                        ? String(localized: "Nutzt \(account.alias) mit eigenem Profilordner.", bundle: .main)
                        : String(localized: "Nutzt die lokale Antigravity-Anmeldung (~/.gemini).", bundle: .main),
                    systemImage: "person.crop.circle.badge.checkmark",
                )
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            } else {
                Label(
                    String(
                        localized: "Kein Google-AI-Konto hinzugefügt. Unter Accounts verbinden oder anlegen.",
                        bundle: .main,
                    ),
                    systemImage: "person.crop.circle.badge.exclamationmark",
                )
                .font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    var antigravityModels: [RuntimeModelChoice] {
        let live = RuntimeProviderCatalog.models(from: controller.state(for: antigravityAccountID))
        return RuntimeProviderCatalog.withCurrent(
            live.isEmpty ? AntigravityModelCatalog.fallbackChoices : live,
            current: antigravityModel,
            efforts: AntigravityLaunchPlanner.efforts,
        )
    }

    var antigravityFooter: some View {
        HStack(spacing: CockpitSpacing.small) {
            Spacer()
            Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button(String(localized: "Google-AI-Session starten", bundle: .main)) {
                Task {
                    guard let directory = await resolvedWorkingDirectory() else { return }
                    submitAntigravity?(.init(
                        accountID: antigravityAccountID,
                        model: antigravityModel,
                        effort: antigravityEffort,
                        permissions: permissions,
                        workingDirectory: directory,
                        agentMode: agentMode,
                        skipInterview: skipInterview,
                    ))
                    dismiss()
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(CockpitSignalActionButtonStyle())
            .disabled(
                !workingDirectoryIsValid
                    || !permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess)
                    || AntigravityAccountsController.shared.account(antigravityAccountID) == nil,
            )
        }
    }
}
