import CoreDomain
import DesignSystem
import SwiftUI

/// The session's reply to a message the Cockpit delivered, shown right below it. While it is
/// still being written it says so, but only as long as an answer is plausible.
struct OrchestrationDecisionResponse: View {
    let decision: OrchestrationDecision
    let projectName: String

    var body: some View {
        if let response = decision.response {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "text.bubble").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(String(localized: "\(projectName) antwortet", bundle: .main))
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if isStillWriting {
                        ProgressView().controlSize(.mini)
                            .accessibilityLabel(String(localized: "schreibt noch", bundle: .main))
                    }
                }
                CollapsibleBlock(collapsedHeight: 180) {
                    CockpitMarkdownView(response).font(.callout)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var isStillWriting: Bool {
        decision.responseComplete != true
            && Date().timeIntervalSince(decision.updatedAt) < OrchestrationThreadStatus.answerTimeout
    }
}

extension OrchestrationDecision {
    /// Entries worth the user's attention: messages, questions, real interventions and open items.
    /// An observation the orchestrator did not deliver is never important on its own.
    var isImportant: Bool {
        guard deliveryState != .notRequested else { return false }
        if let kind = actionKind, [.userReply, .answer, .delegation, .completion].contains(kind) {
            return true
        }
        return [.proposed, .preparingDelivery, .sending, .accepted, .effective, .failed, .unknown]
            .contains(deliveryState)
    }

    /// Delivery details are only worth showing when something went wrong.
    var visibleOutcome: String? {
        guard let outcome, [.failed, .unknown, .cancelled, .superseded].contains(deliveryState) else { return nil }
        return outcome
    }
}
