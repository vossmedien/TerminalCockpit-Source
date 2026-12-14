import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import SessionFeature
import SwiftUI

struct PermissionSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: PendingPermissionSelection
    let submit: (SessionPermissionConfiguration, SessionHandoffTurnPolicy) -> Void
    @State private var permissions: SessionPermissionConfiguration
    @State private var acknowledgesFullAccess = false
    @State private var turnPolicy = SessionHandoffTurnPolicy.waitForCompletion

    init(
        request: PendingPermissionSelection,
        submit: @escaping (SessionPermissionConfiguration, SessionHandoffTurnPolicy) -> Void,
    ) {
        self.request = request
        self.submit = submit
        _permissions = State(initialValue: request.session.permissions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Berechtigungen ändern", bundle: .main)).font(.cockpitSignal(.headline))
                Text(String(localized: "Thread, Projekt, Account und Modell bleiben erhalten.", bundle: .main))
                    .font(.callout)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Form {
                PermissionConfigurationPicker(
                    permissions: $permissions,
                    acknowledgesFullAccess: $acknowledgesFullAccess,
                )
                if request.sourceIsActive {
                    Picker(String(localized: "Aktiver Turn", bundle: .main), selection: $turnPolicy) {
                        Text("Fertigwerden lassen").tag(SessionHandoffTurnPolicy.waitForCompletion)
                        Text("Jetzt unterbrechen").tag(SessionHandoffTurnPolicy.interruptActiveTurn)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Berechtigungen anwenden", bundle: .main)) {
                    submit(permissions, turnPolicy)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(!permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess))
            }
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 440, idealWidth: 560, minHeight: 340, idealHeight: 450)
    }
}
