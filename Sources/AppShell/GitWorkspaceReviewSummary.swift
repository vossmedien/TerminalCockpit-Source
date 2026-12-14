import DesignSystem
import ProjectFeature
import SwiftUI

struct GitWorkspaceReviewSummary: View {
    let review: GitWorkspaceReview
    let preview: GitIntegrationPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(review.committedPaths.count) geänderte Pfade · \(review.commits.count) Commits")
                if review.commitsTruncated {
                    Text("weitere Commits vorhanden").foregroundStyle(CockpitSignal.secondary)
                }
                Spacer()
                Text(review.observedAt, style: .time).foregroundStyle(CockpitSignal.secondary)
            }
            Text(
                """
                Quelle \(review.source.head.prefix(10)) · Ziel \(review.target.head.prefix(10)) \
                · Basis \(review.base.prefix(10))
                """,
            )
            .font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            if !review.source.isClean || !review.target.isClean {
                Label(
                    "Uncommittierte Änderungen vorhanden – vor Integration prüfen und committen.",
                    systemImage: "pencil",
                )
                .foregroundStyle(CockpitSignal.Role.review.text)
                Text(
                    """
                    Quelle: \(review.sourceUncommittedPaths.count) Pfade \
                    · Ziel: \(review.targetUncommittedPaths.count) Pfade
                    """,
                )
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if let preview {
                if preview.hasConflicts {
                    Label(
                        "Merge-Konflikte: \(preview.conflictingPaths.joined(separator: ", "))",
                        systemImage: "exclamationmark.triangle",
                    )
                    .foregroundStyle(CockpitSignal.Role.error.text).textSelection(.enabled)
                } else {
                    Label("Geprüfte Commits lassen sich konfliktfrei zusammenführen.", systemImage: "checkmark.circle")
                        .foregroundStyle(CockpitSignal.Role.done.text)
                }
            }
            DisclosureGroup("Commits und Prüfbelege") {
                VStack(alignment: .leading) {
                    ForEach(review.commits, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                    Text(
                        """
                        Git-Stand und Konfliktvorschau geprüft. Tests und fachliche Abnahme \
                        aus dem Aufgabenbericht berücksichtigen.
                        """,
                    )
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
        }
        .font(.callout)
        .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
    }
}
