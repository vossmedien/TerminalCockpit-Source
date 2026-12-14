import CoreDomain
import SwiftUI

/// Omitted fields preserve each selected session's individual permissions.
struct BulkPermissionControls: View {
    @Binding var sandboxMode: CodexSandboxMode?
    @Binding var approvalPolicy: CodexApprovalPolicy?
    @Binding var acknowledgesFullAccess: Bool

    var body: some View {
        Picker("Dateizugriff", selection: $sandboxMode) {
            Text("Beibehalten").tag(nil as CodexSandboxMode?)
            ForEach(CodexSandboxMode.allCases, id: \.self) { mode in
                Text(verbatim: mode.title).tag(Optional(mode))
            }
        }
        Picker("Rückfragen", selection: $approvalPolicy) {
            Text("Beibehalten").tag(nil as CodexApprovalPolicy?)
            ForEach(CodexApprovalPolicy.allCases, id: \.self) { policy in
                Text(verbatim: policy.title).tag(Optional(policy))
            }
        }
        if sandboxMode == .fullAccess {
            Toggle("Dateisystemschutz für diese Auswahl deaktivieren", isOn: $acknowledgesFullAccess)
            Text("Vollzugriff gilt für alle ausgewählten Sessions.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
