import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

struct PermissionConfigurationPicker: View {
    @Binding var permissions: SessionPermissionConfiguration
    @Binding var acknowledgesFullAccess: Bool

    var body: some View {
        Picker("Dateizugriff", selection: sandboxBinding) {
            ForEach(CodexSandboxMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
        Text(permissions.sandboxMode.explanation)
            .font(.callout)
            .foregroundStyle(CockpitSignal.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Picker(String(localized: "Rückfragen", bundle: .main), selection: approvalBinding) {
            ForEach(CodexApprovalPolicy.allCases, id: \.self) { policy in
                Text(policy.title).tag(policy)
            }
        }
        Text(permissions.approvalPolicy.explanation)
            .font(.callout)
            .foregroundStyle(CockpitSignal.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Text(
            String(
                localized: "Dateizugriff legt die Sandbox fest; Rückfragen bestimmen, wann Codex eine gesonderte ",
                bundle: .main,
            )
                + String(localized: "Freigabe anfordern darf.", bundle: .main),
        )
        .font(.caption)
        .foregroundStyle(CockpitSignal.secondary)
        .fixedSize(horizontal: false, vertical: true)

        if permissions.sandboxMode == .fullAccess {
            Toggle(
                String(localized: "Dateisystemschutz für diese Auswahl deaktivieren", bundle: .main),
                isOn: $acknowledgesFullAccess,
            )
            .toggleStyle(.checkbox)
            Text(String(
                localized:
                "Vollzugriff ist für Aufgaben gedacht, die bewusst außerhalb des Projektordners arbeiten sollen.",
                bundle: .main,
            ))
            .font(.callout)
            .foregroundStyle(CockpitSignal.secondary)
        }

        LabeledContent {
            Text(permissions.commandLineArguments.joined(separator: " "))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } label: {
            Text("Wirksame Argumente")
                .frame(width: 104, alignment: .trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sandboxBinding: Binding<CodexSandboxMode> {
        Binding(
            get: { permissions.sandboxMode },
            set: { mode in
                permissions = SessionPermissionConfiguration(
                    sandboxMode: mode,
                    approvalPolicy: permissions.approvalPolicy,
                )
                acknowledgesFullAccess = false
            },
        )
    }

    private var approvalBinding: Binding<CodexApprovalPolicy> {
        Binding(
            get: { permissions.approvalPolicy },
            set: { policy in
                permissions = SessionPermissionConfiguration(
                    sandboxMode: permissions.sandboxMode,
                    approvalPolicy: policy,
                )
            },
        )
    }
}

extension CodexSandboxMode {
    var title: String {
        switch self {
        case .readOnly: String(localized: "Nur lesen", bundle: .main)
        case .workspaceWrite: String(localized: "Im Projekt arbeiten", bundle: .main)
        case .fullAccess: String(localized: "Vollzugriff", bundle: .main)
        }
    }

    var explanation: String {
        switch self {
        case .readOnly: String(
                localized: "In der Sandbox darf Codex Dateien lesen; Schreibzugriffe werden blockiert.",
                bundle: .main,
            )
        case .workspaceWrite: String(
                localized: "In der Sandbox darf Codex im Projektordner arbeiten; andere Ordner bleiben geschützt.",
                bundle: .main,
            )
        case .fullAccess:
            String(
                localized:
                "Codex kann ohne Dateisystem-Sandbox auf alle für deinen Benutzer erreichbaren Dateien zugreifen.",
                bundle: .main,
            )
        }
    }

    var symbol: String {
        switch self {
        case .readOnly: "lock"
        case .workspaceWrite: "folder.badge.gearshape"
        case .fullAccess: "lock.open"
        }
    }
}

extension CodexApprovalPolicy {
    var title: String {
        switch self {
        case .untrusted: String(localized: "Unbekannte Befehle bestätigen", bundle: .main)
        case .onRequest: String(localized: "Bei Bedarf nachfragen", bundle: .main)
        case .never: String(localized: "Nie nachfragen", bundle: .main)
        }
    }

    var explanation: String {
        switch self {
        case .untrusted: String(
                localized: "Codex fragt vor Befehlen nach, die nicht als vertrauenswürdig eingestuft sind.",
                bundle: .main,
            )
        case .onRequest: String(
                localized: "Codex kann bei Bedarf eine ausdrückliche Freigabe anfordern.",
                bundle: .main,
            )
        case .never: String(
                localized: "Codex stellt keine Freigabefragen; blockierte Aktionen schlagen stattdessen fehl.",
                bundle: .main,
            )
        }
    }
}
