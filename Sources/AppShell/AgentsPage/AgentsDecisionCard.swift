import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// The waiting thing the user picked, above the composer (TC#134): the whole question, never cut, with
/// its answer buttons. Free text goes through the page's composer, which names the session as recipient.
struct AgentsDecisionCard: View {
    let item: AgentsWaitingItem
    let position: Int
    let count: Int
    let controller: OrchestrationController
    let requests: OrchestrationRequests
    /// Moves the composer to this request's session; nil when it already writes there or cannot.
    var write: (() -> Void)?
    let later: () -> Void

    /// The most the question and its answers take before they scroll (TC#150): the card stays at about a
    /// third of the chat, its head and the composer below it stay in view.
    static let contentLimit: CGFloat = 260
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(item.kind.title)
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.onColor)
                    .padding(.horizontal, 10).frame(height: 24)
                    .background(CockpitSignal.action, in: Capsule())
                Text(item.project).font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                meta
                Spacer(minLength: 8)
                if let write {
                    Button(String(localized: "Antwort schreiben", bundle: .main), action: write)
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
                Button(String(localized: "Später", bundle: .main), action: later)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .help(String(
                        localized: "Frage offen lassen und wieder an den Orchestrator schreiben", bundle: .main,
                    ))
            }
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            // Overlay scrollers hide at rest; once answers sit below the cap the bar stays to say so.
            .scrollIndicators(contentHeight > Self.contentLimit ? .visible : .automatic)
            .frame(height: min(max(contentHeight, 1), Self.contentLimit))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CockpitSignalCard(tint: CockpitSignal.action, padding: 0))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "\(item.kind.title) von \(item.project)", bundle: .main))
    }

    private var meta: some View {
        HStack(spacing: 4) {
            if let date = item.date {
                Text(date, format: .relative(presentation: .named))
            }
            if count > 1 {
                Text(String(localized: "· \(position) von \(count)", bundle: .main))
            }
        }
        .font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
    }

    @ViewBuilder private var content: some View {
        switch item {
        case let .request(request):
            if request.wholeDialogStart == nil {
                AgentsQuestionText(text: request.presentedText)
            }
            OrchestrationRequestRow(
                request: request, answer: { requests.answer(request, $0) }, open: { requests.open(request) },
                choose: { requests.choose(request, $0) }, showsText: false, showsReply: false,
            )
        case let .proposal(decision, _):
            OrchestrationProposalRow(decision: decision, controller: controller)
        }
    }
}

/// The question as its card shows it (TC#150): the paragraph that asks, without the option lines its buttons
/// carry; "Ganze Frage lesen" opens the rest inside the card's scrolling content.
struct AgentsQuestionText: View {
    let text: CockpitQuestionText
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            markdown(isExpanded || text.ask.isEmpty ? text.full : text.ask)
                .lineLimit(canExpand && !isExpanded ? 4 : nil)
            if canExpand {
                Button {
                    withAnimation(CockpitMotion.standard(reduceMotion: reduceMotion)) { isExpanded.toggle() }
                } label: {
                    Label(
                        isExpanded
                            ? String(localized: "Weniger", bundle: .main)
                            : String(localized: "Ganze Frage lesen", bundle: .main),
                        systemImage: isExpanded ? "chevron.up" : "chevron.down",
                    )
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
    }

    /// Only a question with a shorter ask is clipped to four lines; anything else shows in full (the card scrolls).
    private var canExpand: Bool {
        text.hasMore && !text.ask.isEmpty
    }

    private func markdown(_ string: String) -> some View {
        CockpitMarkdownView(string).font(.body).foregroundStyle(CockpitSignal.paper)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The empty chat of the Agents page: what to do here, and two starts that fill the composer.
struct OrchestrationChatWelcome: View {
    let fill: (String) -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkle").font(.system(size: 22, weight: .semibold))
                .foregroundStyle(CockpitSignal.review).frame(width: 52, height: 52)
                .background(
                    CockpitSignal.review.opacity(0.16), in: RoundedRectangle(cornerRadius: 17, style: .continuous),
                )
                .accessibilityHidden(true)
            Text(String(localized: "Was steht an?", bundle: .main))
                .font(.system(size: 34, weight: .black, design: .rounded)).foregroundStyle(CockpitSignal.paper)
            Text(String(
                localized: """
                Gib einen Auftrag oder frag nach dem Stand. \
                Was läuft und was auf dich wartet, steht rechts.
                """,
                bundle: .main,
            ))
            .foregroundStyle(CockpitSignal.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            HStack(spacing: 10) {
                start(String(localized: "Was ist seit gestern passiert?", bundle: .main))
                start(String(localized: "Auftrag an ein Projekt geben", bundle: .main))
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func start(_ text: String) -> some View {
        Button(text) { fill(text) }.buttonStyle(CockpitSignalCapsuleButtonStyle())
    }
}
