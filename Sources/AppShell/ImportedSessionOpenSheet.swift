import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

struct ImportedSessionOpenSheet: View {
    enum Purpose: Equatable {
        case open
        case orchestration
    }

    @Environment(\.dismiss) private var dismiss
    let title: String
    let accountName: String
    let modelDescription: String
    let purpose: Purpose
    let open: (SessionPermissionConfiguration) -> Void
    @State private var permissions: SessionPermissionConfiguration
    @State private var acknowledgesFullAccess = false

    init(
        request: PendingImportedSessionOpen,
        open: @escaping (SessionPermissionConfiguration) -> Void,
    ) {
        title = request.request.reference.title
        accountName = request.request.reference.account.name
        let reference = request.request.reference
        let model = reference.model ?? String(localized: "Aus der Sitzung übernehmen", bundle: .main)
        modelDescription = [model, reference.reasoning].compactMap(\.self).joined(separator: " · ")
        purpose = .open
        self.open = open
        let prefersFullAccess = Self.prefersFullAccess
        _permissions = State(initialValue: prefersFullAccess ? .fullAccessNoApproval : reference.permissions)
        _acknowledgesFullAccess = State(initialValue: prefersFullAccess)
    }

    /// The user's explicit global "--yolo" preference also preselects full access here; the
    /// sheet still shows the effective permissions and needs the user's confirmation.
    private static var prefersFullAccess: Bool {
        UserDefaults.cockpit.bool(forKey: "cockpit.sessions.default-full-access")
    }

    init(
        session: WorkspaceSession,
        purpose: Purpose = .open,
        open: @escaping (SessionPermissionConfiguration) -> Void,
    ) {
        title = session.session
        accountName = session.account
        modelDescription = [session.model, session.reasoning].joined(separator: " · ")
        self.purpose = purpose
        self.open = open
        let prefersFullAccess = Self.prefersFullAccess
        _permissions = State(initialValue: prefersFullAccess ? .fullAccessNoApproval : session.permissions)
        _acknowledgesFullAccess = State(initialValue: prefersFullAccess)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.large) {
            Text(purpose == .orchestration
                ? String(localized: "Lokale Codex-Sitzung verbinden", bundle: .main)
                : String(localized: "Lokale Codex-Sitzung öffnen", bundle: .main))
                .font(.cockpitSignal(.title2))
                .foregroundStyle(CockpitSignal.paper)
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(CockpitSignal.paper)
            Text(purpose == .orchestration
                ? String(
                    localized: """
                    Prüfe die Berechtigungen für die Verbindung. Die Sitzung wird ausgewählt; \
                    die Orchestrierung bleibt bis zum bewussten Fortsetzen pausiert.
                    """,
                    bundle: .main,
                )
                : String(
                    localized: """
                    Prüfe die Berechtigungen für diese Übernahme. Eine laufende Sitzung muss zuvor beendet sein; \
                    ein aktives Goal kann nach dem Öffnen selbstständig weiterarbeiten.
                    """,
                    bundle: .main,
                ))
                .font(.callout)
                .foregroundStyle(CockpitSignal.secondary)
            LabeledContent(String(localized: "Account", bundle: .main)) {
                Text(accountName)
            }
            LabeledContent(String(localized: "Modell", bundle: .main)) {
                Text(modelDescription)
            }
            Form {
                PermissionConfigurationPicker(
                    permissions: $permissions,
                    acknowledgesFullAccess: $acknowledgesFullAccess,
                )
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: .infinity)
            HStack(spacing: CockpitSpacing.small) {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(purpose == .orchestration
                    ? String(localized: "Verbinden und auswählen", bundle: .main)
                    : String(localized: "Session öffnen", bundle: .main)) {
                        open(permissions)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(!permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess))
            }
        }
        .padding(CockpitSpacing.xxLarge)
        .cockpitResizableSheet(minWidth: 480, idealWidth: 640, minHeight: 420, idealHeight: 560)
    }
}
