import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// Everything that waits for the user, at the top: the orchestrator's questions, approvals and
/// input sessions asked for, and proposals to review.
struct OrchestrationAttentionSection: View {
    let controller: OrchestrationController
    let projectName: (OrchestrationTaskID) -> String
    let requests: [CockpitQuestion]
    var proposals: [OrchestrationDecision] = []
    var answerRequest: (CockpitQuestion, String) -> Void = { _, _ in }
    var openRequest: (CockpitQuestion) -> Void = { _ in }
    var chooseRequest: (CockpitQuestion, TerminalChoice) -> Bool = { _, _ in false }
    var project: String?
    var showsEmptyState = false
    /// The board shows its own column header.
    var showsHeader = true

    var body: some View {
        let count = proposals.count + requests.count
        if count > 0 || showsEmptyState {
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                if showsHeader {
                    OrchestrationSectionHeader(title: String(localized: "Braucht dich", bundle: .main), count: count)
                }
                if count == 0, !showsHeader {
                    OrchestrationBoardEmpty(
                        text: String(
                            localized: "Nichts wartet auf dich. Sobald eine Session dich braucht, steht sie hier.",
                            bundle: .main,
                        ),
                        symbol: "cup.and.saucer",
                    )
                } else if count == 0 {
                    Label(String(localized: "Nichts wartet auf dich.", bundle: .main), systemImage: "checkmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, CockpitSpacing.small)
                }
                ForEach(requests) { request in
                    OrchestrationAttentionCard(
                        kind: .init(request.route),
                        project: request.project,
                        date: request.askedAt,
                    ) {
                        OrchestrationRequestRow(
                            request: request, answer: { answerRequest(request, $0) }, open: { openRequest(request) },
                            choose: { chooseRequest(request, $0) },
                        )
                    }
                }
                ForEach(proposals, id: \.actionID) { decision in
                    OrchestrationAttentionCard(
                        kind: .proposal,
                        project: projectName(decision.taskID),
                        date: decision.createdAt,
                    ) {
                        OrchestrationProposalRow(decision: decision, controller: controller)
                    }
                }
            }
        }
    }
}

/// A card in "Braucht dich": what kind of request, from which project, since when.
struct OrchestrationAttentionCard<Content: View>: View {
    enum Kind {
        case question, approval, input, proposal

        init(_ route: CockpitQuestion.Route) {
            switch route {
            case .delegation: self = .approval
            case .orchestration, .codexAsync: self = .question
            case .terminal, .openOnly, .goalWait: self = .input
            }
        }

        var title: String {
            switch self {
            case .question: String(localized: "Rückfrage", bundle: .main)
            case .approval: String(localized: "Freigabe", bundle: .main)
            case .input: String(localized: "Eingabe", bundle: .main)
            case .proposal: String(localized: "Vorschlag", bundle: .main)
            }
        }

        var symbol: String {
            switch self {
            case .question: "questionmark.bubble.fill"
            case .approval: "checkmark.shield.fill"
            case .input: "keyboard.fill"
            case .proposal: "lightbulb.fill"
            }
        }

        var tint: Color {
            switch self {
            case .question, .input: .orange
            case .approval: .blue
            case .proposal: .purple
            }
        }
    }

    let kind: Kind
    let project: String
    let date: Date?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(kind.title, systemImage: kind.symbol)
                    .font(.caption.weight(.semibold)).foregroundStyle(kind.tint)
                Text(project).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 6)
                if let date {
                    Text(date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                }
            }
            content
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            .quaternary.opacity(0.35),
            in: RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous),
        )
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: CockpitRadius.tile, bottomLeadingRadius: CockpitRadius.tile)
                .fill(kind.tint.opacity(0.8)).frame(width: 3)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "\(kind.title) von \(project)", bundle: .main))
    }
}
