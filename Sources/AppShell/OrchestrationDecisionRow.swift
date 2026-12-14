import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// One timeline entry: what the orchestrator saw, what it asked the session for (folded away),
/// and how the session answered.
struct OrchestrationDecisionRow: View {
    let decision: OrchestrationDecision
    let projectName: String
    @State private var showsInstruction = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            OrchestrationKindIcon(kind: decision.actionKind, state: decision.deliveryState)
            VStack(alignment: .leading, spacing: 6) {
                header
                content
                if let outcome = decision.visibleOutcome {
                    Label(outcome, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(CockpitSignal.workingText).lineLimit(3)
                }
                OrchestrationDecisionResponse(decision: decision, projectName: projectName)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(decision.actionKind == .userReply ? String(localized: "Du", bundle: .main) : projectName)
                .font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
            if decision.actionKind == .userReply {
                Text(String(localized: "an \(projectName)", bundle: .main)).font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            } else if let title = OrchestrationKindIcon.title(for: decision.actionKind) {
                Text(title).font(.caption.weight(.medium)).foregroundStyle(CockpitSignal.secondary)
            }
            Spacer(minLength: 6)
            Text(decision.createdAt.formatted(date: .omitted, time: .shortened))
                .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
        }
    }

    @ViewBuilder
    private var content: some View {
        if decision.actionKind == .userReply {
            CockpitMarkdownView(decision.proposal).font(.callout)
                .foregroundStyle(CockpitSignal.paper)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(
                    CockpitSignal.surfaceRaised,
                    in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
                )
                .overlay { CockpitSignalOutline(radius: CockpitSignal.rowRadius) }
        } else {
            CockpitMarkdownText(decision.reason).font(.callout).foregroundStyle(CockpitSignal.secondary)
                .lineLimit(showsInstruction ? nil : 3).textSelection(.enabled)
            if !decision.proposal.isEmpty {
                instruction
            }
        }
    }

    private var instruction: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showsInstruction.toggle() }
            } label: {
                Label(
                    decision.deliveryState == .notRequested
                        ? String(localized: "Empfehlung, nicht zugestellt", bundle: .main)
                        : String(localized: "Auftrag an die Session", bundle: .main),
                    systemImage: showsInstruction ? "chevron.down" : "chevron.right",
                )
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(CockpitInlineButtonStyle()).foregroundStyle(CockpitSignal.secondary)
            .accessibilityValue(showsInstruction
                ? String(localized: "ausgeklappt", bundle: .main) : String(localized: "eingeklappt", bundle: .main))
            if showsInstruction {
                CockpitMarkdownView(decision.proposal).font(.callout)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Capsule().fill(CockpitSignal.trackOff).frame(width: 2) }
            }
        }
    }
}

/// A round symbol per kind of entry, so the timeline can be scanned without reading.
struct OrchestrationKindIcon: View {
    let kind: OrchestrationActionKind?
    let state: OrchestrationDeliveryState

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(CockpitSignal.surfaceRaised, in: Circle())
            .overlay { Circle().strokeBorder(CockpitSignal.stroke) }
            .accessibilityHidden(true)
    }

    static func title(for kind: OrchestrationActionKind?) -> String? {
        switch kind {
        case .userReply: String(localized: "Du", bundle: .main)
        case .answer: String(localized: "Beantwortet", bundle: .main)
        case .delegation: String(localized: "Delegation", bundle: .main)
        case .completion: String(localized: "Abschluss", bundle: .main)
        case .quotaPause: String(localized: "Kontingent", bundle: .main)
        case .followup, .peerInformation, nil: nil
        }
    }

    private var symbol: String {
        switch kind {
        case .userReply: "person.fill"
        case .answer: "bubble.left.and.bubble.right.fill"
        case .delegation: "arrow.triangle.branch"
        case .completion: "flag.checkered"
        case .quotaPause: "pause.fill"
        case .followup, .peerInformation, nil: state == .notRequested ? "eye" : "arrow.turn.down.right"
        }
    }

    private var tint: Color {
        switch kind {
        case .userReply: CockpitSignal.paper
        case .answer: CockpitSignal.info
        case .delegation: CockpitSignal.review
        case .completion: CockpitSignal.doneText
        case .quotaPause: CockpitSignal.workingText
        case .followup, .peerInformation, nil: state == .notRequested ? CockpitSignal.secondary : CockpitSignal.doneText
        }
    }
}
