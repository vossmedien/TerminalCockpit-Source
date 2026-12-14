import CodexAPI
import CoreDomain
import DesignSystem
import SwiftUI

struct RuntimeSwitchPreviewView: View {
    let preview: RuntimeSwitchPreview
    let source: WorkspaceSession
    let targetAccount: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Label(String(localized: "Kontextvorschau", bundle: .main), systemImage: "doc.text.magnifyingglass")
                    .font(.cockpitSignal(.title3))
                identity
                scope
                section(
                    String(localized: "Offene Entscheidungen", bundle: .main),
                    text: preview.pendingQuestion ?? String(
                        localized: "Keine erkannte offene Rückfrage.",
                        bundle: .main,
                    ),
                )
                if let goal = preview.context.goal {
                    section(String(localized: "Ziel", bundle: .main), text: goal)
                }
                if let plan = preview.observedPlan {
                    section(String(localized: "Letzter Plan", bundle: .main), text: plan)
                }
                history
                if let instructions = preview.context.lastPlan, instructions != preview.observedPlan {
                    DisclosureGroup(String(localized: "Übertragene Anweisungen", bundle: .main)) {
                        CockpitMarkdownText(instructions).font(.callout).textSelection(.enabled)
                    }
                }
            }
            .padding(.trailing, 8)
        }
        .frame(maxHeight: 440)
        .accessibilityIdentifier("handoff.preview")
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "\(source.project) · \(source.session)").font(.headline)
            Text(verbatim: "\(source.account) · \(source.model)")
            Label { Text(verbatim: destinationTitle) } icon: { Image(systemName: "arrow.down") }
            Text(preview.capturedAt, format: .dateTime.hour().minute().second())
                .foregroundStyle(CockpitSignal.secondary)
            if let goal = preview.nativeGoal {
                Text(String(
                    localized: "Natives Ziel: \(RuntimeSwitchPreviewText.goalState(goal.state))",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            Text(verbatim: preview.sourcePath).font(.caption).foregroundStyle(CockpitSignal.secondary)
                .textSelection(.enabled)
        }
    }

    private var destinationTitle: String {
        RuntimeProviderCatalog.title(preview.target.provider) + " · " + targetAccount + " · "
            + preview.target.model + " · " + (preview.target.reasoningEffort ?? source.reasoning)
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                RuntimeSwitchPreviewText.mode(preview.mode),
                systemImage: preview.mode == .independentCopy ? "plus.square.on.square" : "arrow.triangle.swap",
            )
            ForEach(RuntimeSwitchPreviewText.coverage(preview), id: \.self) { line in
                Text(line).font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Verlauf", bundle: .main)).font(.headline)
            ForEach(Array(preview.context.visibleHistory.enumerated()), id: \.offset) { _, message in
                VStack(alignment: .leading, spacing: 4) {
                    Text(message.role == .user ? String(localized: "Du", bundle: .main) : String(
                        localized: "Agent",
                        bundle: .main,
                    ))
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                    CockpitMarkdownText(message.text).font(.callout).textSelection(.enabled)
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(CockpitSignal.surface, in: .rect(cornerRadius: CockpitSignal.rowRadius))
            }
        }
    }

    private func section(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            CockpitMarkdownText(text).font(.callout).textSelection(.enabled)
        }
    }
}
