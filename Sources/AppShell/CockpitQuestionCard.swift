import CockpitInboxFeature
import DesignSystem
import InboxFeature
import SwiftUI

/// One question as a compact card: who asks and the ask, the answer controls, and the session and
/// snooze as small icons in the header instead of a row of their own (13.10.2026: two cards filled
/// half the window).
struct CockpitQuestionCard: View {
    let question: CockpitQuestion
    /// Preserve an answer whose delivery is not confirmed; it may already be in the terminal. One a lead's
    /// journal took is delivered and stays away (`shownUnsent`, TC#329).
    var unsent: String?
    let answer: (String) -> Void
    let open: () -> Void
    /// "Zurückstellen": 1 Std., 4 Std. or until tomorrow 08:00; it answers nothing (`CockpitQuestionSnoozeStore`).
    let snooze: (InboxSnoozeOption) -> Void
    var choose: (TerminalChoice) -> Bool = { _ in false }
    /// The floating stack's width; `nil` fills the column of a side panel (Canvas „Live“, queue, inspector).
    var width: CGFloat? = CockpitNoticeLayout.width
    @Environment(\.questionDialogSubmit) private var submitDialog
    @Environment(\.sessionEndActions) private var endActions
    @State private var pendingEnd: CockpitSessionNotificationActions.Kind?
    private var drafts: CockpitQuestionDrafts {
        .shared
    }

    private var text: CockpitQuestionText {
        question.presentedText
    }

    /// A delegation's words are read for a provider name and a "ja"; paths must not join them.
    private var isDelegation: Bool {
        if case .delegation = question.route {
            true
        } else {
            false
        }
    }

    /// The whole dialog's form carries its own text fields and send button.
    private var asksWholeDialog: Bool {
        submitDialog != nil && question.wholeDialogStart != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            // The form lists every question itself; the page's ask above it would repeat one.
            if !asksWholeDialog {
                CockpitQuestionBody(text: text, fields: question.cardFields)
            } else {
                QuestionCardDecisionMeta(fields: question.cardFields)
            }
            if case let .delegation(id) = question.route {
                DelegationApprovalButtons(id: id, answer: answer)
            }
            // Resuming is among the goal wait's choices; only beside the coordinator's suggestions its own button.
            if question.route == .goalWait,
               !question.textChoices.contains(where: { $0.answer == CockpitClaudeGoalWaits.resumeAnswer }) {
                // Resuming is the calm default, not a destructive or primary action.
                Button(CockpitClaudeGoalWaits.resumeAnswer) { answer(CockpitClaudeGoalWaits.resumeAnswer) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).font(.caption)
            }
            if shownUnsent != nil {
                Label(
                    String(
                        localized: "Die Zustellung deiner Antwort ist nicht bestätigt. Bitte in der Session prüfen.",
                        bundle: .main,
                    ),
                    systemImage: "exclamationmark.triangle.fill",
                )
                .font(.caption.weight(.medium)).foregroundStyle(CockpitSignal.actionText)
            }
            QuestionChoices(question: question, chooseInTerminal: choose, answer: answer)
            // A selection takes keys; a typed answer goes through its own free-text option.
            if !asksWholeDialog,
               question.freeTextChoice != nil || (question.choices.isEmpty && question.route != .openOnly) {
                CockpitReplyComposer(
                    placeholder: String(localized: "Antwort schreiben …", bundle: .main), text: replyBinding,
                    allowsAttachments: !isDelegation, send: send,
                )
            }
        }
        .foregroundStyle(CockpitSignal.paper)
        .cockpitNoticeCard(rank: .decision, width: width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(CockpitNoticeRank.decision.label): \(question.asker)"))
        .onAppear { restoreUnsent(shownUnsent) }
        .onChange(of: unsent) { _, text in restoreUnsent(Self.unsentShown(text, for: question)) }
    }

    private var shownUnsent: String? {
        Self.unsentShown(unsent, for: question)
    }

    /// The unsent words the card offers again: none the lead's journal already took (TC#329).
    static func unsentShown(_ unsent: String?, for question: CockpitQuestion) -> String? {
        guard let unsent, !CockpitLeadAnswerJournal.took(unsent, for: question) else { return nil }
        return unsent
    }

    /// The draft outlives the card: another card opened meanwhile must not take the words.
    private var replyBinding: Binding<String> {
        Binding(get: { drafts.reply(for: question.id) }, set: { drafts.setReply($0, for: question.id) })
    }

    private func restoreUnsent(_ text: String?) {
        if let text, drafts.reply(for: question.id).isEmpty {
            drafts.setReply(text, for: question.id)
        }
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            CockpitNoticeSymbol(rank: .decision)
            VStack(alignment: .leading, spacing: 1) {
                Text(question.asker).font(.cockpitSignal(.callout, .heavy)).lineLimit(1)
                Text(text.status ?? String(localized: "braucht deine Entscheidung", bundle: .main))
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.actionText).lineLimit(1)
            }
            Spacer(minLength: CockpitSpacing.xSmall)
            if let shortID = CockpitQuestionShortIDs.shared.label(for: question.id) {
                // Data, not costume: tabular digits, the card's secondary ink (TC#226); copied, not selected (TC#397).
                InboxShortIDText(shortID: shortID)
            }
            if let impact = InboxImpact
                .impactLabel(for: CockpitQuestionShortIDs.shared.blockedCount(for: question.id)) {
                Text(verbatim: impact)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(CockpitSignal.actionText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(CockpitSignal.surfaceRaised))
                    .overlay(Capsule().strokeBorder(CockpitSignal.stroke))
                    .help(String(localized: "Anzahl offener Aufträge und Tickets an dieser Frage", bundle: .main))
            }
            headerButton("arrow.up.forward.app", help: String(localized: "Session öffnen", bundle: .main), open)
            CockpitQuestionSnoozeMenu(snooze: snooze)
            if endActions != nil {
                endMenu
            }
        }
        .confirmationDialog(pendingEnd?.title ?? "", isPresented: endConfirmation, presenting: pendingEnd) { kind in
            Button(kind.title, role: .destructive) { endActions?.perform(kind, question.sessionID, nil) }
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) {}
        } message: { kind in
            Text(kind.confirmation)
        }
    }

    private var endConfirmation: Binding<Bool> {
        Binding(get: { pendingEnd != nil }, set: {
            if !$0 {
                pendingEnd = nil
            }
        })
    }

    /// "Ziel beenden" and "Session stoppen" for the asking session, each confirmed first.
    private var endMenu: some View {
        Menu {
            ForEach(CockpitSessionNotificationActions.Kind.allCases, id: \.self) { kind in
                Button(kind.title, role: .destructive) { pendingEnd = kind }
            }
        } label: {
            Image(systemName: "stop.circle").font(.caption.weight(.semibold))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary)
        .help(String(localized: "Ziel beenden oder Session stoppen", bundle: .main))
        .accessibilityLabel(String(localized: "Ziel beenden oder Session stoppen", bundle: .main))
    }

    private func headerButton(_ symbol: String, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.caption.weight(.semibold))
        }
        .buttonStyle(CockpitIconButtonStyle())
        .foregroundStyle(CockpitSignal.secondary)
        .help(help)
        .accessibilityLabel(help)
    }

    private func send() {
        let text = drafts.reply(for: question.id).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        answer(text)
        drafts.setReply("", for: question.id)
    }
}

/// Approve or decline a worker a session asked for.
struct DelegationApprovalButtons: View {
    let id: String
    let answer: (String) -> Void

    var body: some View {
        HStack(spacing: CockpitSpacing.small) {
            Button(String(localized: "Freigeben", bundle: .main)) { answer("ja") }
                .buttonStyle(CockpitSignalActionButtonStyle())
            Button(String(localized: "Ablehnen", bundle: .main), role: .destructive) { answer("nein") }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
        .font(.caption)
    }
}
