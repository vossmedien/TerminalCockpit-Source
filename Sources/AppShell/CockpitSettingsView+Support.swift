import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

extension CockpitSettingsView {
    var accountSettingsSection: some View {
        Section(String(localized: "Accounts & Anmeldung", bundle: .main)) {
            let accountSummary = AccountSettingsSummary.resolve(accountController.accounts)
            Label(accountSummary.title, systemImage: accountSummary.systemImage)
                .foregroundStyle(accountSummary.color)
            supportingText(accountSummary.message)
            Button(
                String(localized: "Accounts und Anmeldung verwalten …", bundle: .main),
                systemImage: "person.2.badge.gearshape",
                action: manageAccounts,
            )
            .disabled(!accountManagementEnabled)
            .accessibilityHint(String(
                localized: "Öffnet die Accountverwaltung direkt für Statusprüfung und erneute Anmeldung",
                bundle: .main,
            ))
            if !accountManagementEnabled {
                supportingText(String(
                    localized: "Die Accountverwaltung ist nur im Hauptfenster verfügbar.",
                    bundle: .main,
                ))
            }
            if !accountController.accounts.isEmpty {
                Picker(
                    String(localized: "Profil für Systemcheck", bundle: .main),
                    selection: $selectedSystemCheckAccountID,
                ) {
                    ForEach(accountController.accounts) { account in
                        Text("\(account.alias) · Profil \(account.shortProfileIdentifier)")
                            .tag(Optional(account.id))
                    }
                }
                .disabled(!accountManagementEnabled)
                Button(
                    String(localized: "Codex-Systemcheck …", bundle: .main),
                    systemImage: "stethoscope",
                    action: presentSelectedSystemCheck,
                )
                .disabled(!accountManagementEnabled || selectedSystemCheckAccountID == nil)
                .accessibilityHint(String(
                    localized:
                    "Öffnet den profilgebundenen Systemcheck. Die Prüfung startet erst nach Bestätigung.",
                    bundle: .main,
                ))
                supportingText(String(
                    localized:
                    "Der Systemcheck kann Netzwerkprüfungen ausführen und nimmt keine automatische Reparatur vor.",
                    bundle: .main,
                ))
            }
        }
    }

    var ideTitle: String {
        preferredIDEPath.isEmpty
            ? String(localized: "Automatisch", bundle: .main)
            : URL(fileURLWithPath: preferredIDEPath).lastPathComponent
    }

    var uiScaleBinding: Binding<CockpitUIScale> {
        Binding(
            get: { CockpitUIScale(rawValue: uiScaleRaw) ?? .system },
            set: { uiScaleRaw = $0.rawValue },
        )
    }

    var previewFontSize: CGFloat {
        CockpitTypography.clampedTerminalFontSize(terminalFontSize)
    }

    var defaultTerminalFontSize: Int {
        Int(CockpitTypography.defaultTerminalFontSize)
    }

    var systemCheckBinding: Binding<Bool> {
        Binding(
            get: { accountController.activeSystemCheck != nil },
            set: { isPresented in
                if !isPresented {
                    accountController.dismissSystemCheck()
                }
            },
        )
    }

    func synchronizeSystemCheckSelection() {
        guard !accountController.accounts.contains(where: { $0.id == selectedSystemCheckAccountID }) else {
            return
        }
        selectedSystemCheckAccountID = accountController.accounts.first?.id
    }

    func presentSelectedSystemCheck() {
        guard let selectedSystemCheckAccountID else { return }
        accountController.presentSystemCheck(id: selectedSystemCheckAccountID)
    }

    func supportingText(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(CockpitSignal.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
