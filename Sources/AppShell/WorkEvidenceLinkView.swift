import CockpitInboxFeature
import SwiftUI

/// A retained, selectable pointer with a separate explicit action for supported references.
struct WorkEvidenceLinkView: View {
    let reference: String
    let actions: WorkEvidenceReferenceActions

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(reference).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action = actions.action(reference) {
                Button { actions.perform(reference) } label: {
                    Image(systemName: action == .revealFile ? "folder" : "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help(title(for: action))
                .accessibilityLabel(title(for: action))
                .accessibilityIdentifier("workEvidence.openReference")
            }
        }.font(.caption)
    }

    private func title(for action: WorkEvidenceReferenceActions.Action) -> String {
        switch action {
        case .openWeb: String(localized: "Webquelle öffnen", bundle: .main)
        case .revealFile: String(localized: "Im Finder zeigen", bundle: .main)
        }
    }
}
