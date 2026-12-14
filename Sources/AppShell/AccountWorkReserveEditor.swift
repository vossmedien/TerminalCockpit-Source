import AccountFeature
import CockpitInboxFeature
import SwiftUI

/// The reserve as edited: off, or the share of the quota that stays for the account.
struct AccountWorkReserveDraft: Equatable {
    var isEnabled: Bool
    var remainingPercent: Int

    init(stored: Int?) {
        isEnabled = stored != nil
        remainingPercent = stored ?? 20
    }

    var value: Int? {
        isEnabled ? remainingPercent : nil
    }

    func differs(from stored: Int?) -> Bool {
        value != stored
    }
}

/// Every change is saved on its own: the switch at once, the stepper after a short pause, and whatever is
/// still pending when the sheet closes. It had its own "Reserve sichern" button, and "Fertig" dropped a
/// switched-off reserve without a word (30.09.2026).
struct AccountWorkReserveEditor: View {
    static let stepperPause: Duration = .milliseconds(600)

    let account: ManagedAccountProfile
    let controller: AccountManagementController
    @State private var draft: AccountWorkReserveDraft
    @State private var pendingSave: Task<Void, Never>?

    init(account: ManagedAccountProfile, controller: AccountManagementController) {
        self.account = account
        self.controller = controller
        _draft = State(initialValue: AccountWorkReserveDraft(stored: account.workReservePercent))
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(String(localized: "Arbeitsreserve aktiv", bundle: .main), isOn: $draft.isEnabled)
                if draft.isEnabled {
                    Stepper(
                        String(localized: "Mindestens \(draft.remainingPercent) % verbleibend", bundle: .main),
                        value: $draft.remainingPercent,
                        in: 0 ... 100,
                    )
                    .accessibilityLabel(String(localized: "Reservegrenze für \(account.alias)", bundle: .main))
                }
                Text(String(
                    localized: """
                    An der Grenze pausiert die Projektarbeit dieses Accounts. Accountwechsel, Abbrechen \
                    und Orchestrator-Steuerung bleiben verfügbar. Die Nutzung kann bis zur nächsten \
                    Kontingentmeldung noch steigen.
                    """,
                    bundle: .main,
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.leading, 20)
        } label: {
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 40)
        .onChange(of: draft.isEnabled) { save(after: nil) }
        .onChange(of: draft.remainingPercent) { save(after: Self.stepperPause) }
        .onChange(of: account.workReservePercent) { _, current in
            guard pendingSave == nil else { return }
            draft = AccountWorkReserveDraft(stored: current)
        }
        .onDisappear { save(after: nil) }
    }

    /// Replaces a save still waiting, so only the last value is written.
    private func save(after pause: Duration?) {
        pendingSave?.cancel()
        guard draft.differs(from: account.workReservePercent) else {
            pendingSave = nil
            return
        }
        // Taken now: a save on closing runs after the view and its state are gone.
        let id = account.id
        let value = draft.value
        pendingSave = Task { @MainActor in
            if let pause {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled else { return }
            }
            _ = await controller.setWorkReserve(id: id, remainingPercent: value)
            pendingSave = nil
        }
    }

    private var summary: String {
        guard let reserve = account.workReservePercent else {
            return String(localized: "Arbeitsreserve: Aus", bundle: .main)
        }
        return String(localized: "Arbeitsreserve: \(reserve) %", bundle: .main)
    }
}
