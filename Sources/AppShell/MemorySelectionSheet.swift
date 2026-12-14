import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import SessionFeature
import SwiftUI

struct MemorySelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: PendingMemorySelection
    let submit: (MemoryPackConfiguration, SessionHandoffTurnPolicy) -> Void
    @State private var memory: MemoryPackConfiguration
    @State private var acknowledgesCrossAccountUse = false
    @State private var turnPolicy = SessionHandoffTurnPolicy.waitForCompletion

    init(
        request: PendingMemorySelection,
        submit: @escaping (MemoryPackConfiguration, SessionHandoffTurnPolicy) -> Void,
    ) {
        self.request = request
        self.submit = submit
        _memory = State(initialValue: request.session.memory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Zusätzliche Erinnerungen", bundle: .main)).font(.cockpitSignal(.headline))
                Text(String(
                    localized: "Thread, Projekt, Account, Modell und Berechtigungen bleiben erhalten.",
                    bundle: .main,
                ))
                .font(.callout)
                .foregroundStyle(CockpitSignal.secondary)
            }
            Form {
                MemoryPackPicker(
                    selection: $memory,
                    projectPath: request.session.path,
                    accountID: request.session.accountID,
                    requiresCrossAccountAcknowledgement: true,
                    acknowledgesCrossAccountUse: $acknowledgesCrossAccountUse,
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
                Button(String(localized: "Memory anwenden", bundle: .main)) {
                    submit(memory, turnPolicy)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(!canApply)
            }
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 460, idealWidth: 580, minHeight: 380, idealHeight: 520)
    }

    private var canApply: Bool {
        !memory.crossesAccountBoundary(sessionAccountID: request.session.accountID)
            || acknowledgesCrossAccountUse
    }
}
