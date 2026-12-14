import CompanionAPI
import SwiftUI

/// One open question, answered right on the card when an option fits there. Everything else, like
/// several selections or more options, opens the answer sheet. `hero` takes the project's colour on
/// "Jetzt"; `inline` sits in a conversation with the project's colour as its outline.
struct QuestionCard: View {
    enum Style {
        case hero, inline
    }

    let question: CompanionQuestion
    /// False inside the question's own session, where the terminal is already open.
    var opensSession = true
    var style = Style.inline
    let act: () -> Void
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @State private var confirmation: PendingAction?
    /// The option that went out from this card: its row stays, the others leave.
    @State private var chosen: String?

    private var hue: Color {
        Theme.hue(for: sync.monogram(for: question).project)
    }

    private var palette: QuestionCardPalette {
        style == .hero ? .hero : .inline(hue: hue)
    }

    /// Only a fragment arrived and nothing can be picked here: the terminal answers it.
    private var leadsToTerminal: Bool {
        !question.hasReadableAsk && !question.isAnswerableHere
    }

    private var wasRefused: Bool {
        commands.delivery(for: question).map { commands.state(of: $0).isFailure } ?? false
    }

    /// A permission the agent waits for keeps its confirmation, like a stop (ADR 0056).
    private var isPermission: Bool {
        sync.sessions[question.sessionID]?.status == .approval
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            QuestionCardHeader(question: question, style: style)
            if leadsToTerminal {
                TerminalQuestionRow(question: question, showsOpen: opensSession)
            } else {
                ask
            }
            // What went out stays on top with its way to the Mac below; a refusal comes before the open options.
            if chosen == nil {
                deliveryStatus
            }
            if !leadsToTerminal {
                QuestionAnswerRows(
                    question: question, palette: palette, chosen: chosen, act: act, decide: confirm, choose: choose,
                    judge: judge,
                )
            }
            if chosen != nil {
                deliveryStatus
            }
            footer
        }
        .foregroundStyle(palette.text).modifier(CardBackground(style: style, hue: hue))
        .onChange(of: question.pageKey) { chosen = nil }
        // The Mac refused the choice: the options are open again.
        .onChange(of: wasRefused) {
            if wasRefused {
                chosen = nil
            }
        }
        .sheet(item: $confirmation) { ConfirmationCard(action: $0).presentationDetents([.medium]) }
        .contextMenu {
            Button("Später (30 Min.)", systemImage: "clock") { commands.hide(question, done: false) }
            Button("Erledigt – ausblenden", systemImage: "checkmark") { commands.hide(question, done: true) }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var deliveryStatus: some View {
        if let delivery = commands.delivery(for: question) {
            QuestionDeliveryStatus(delivery: delivery, state: commands.state(of: delivery))
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(Theme.paper)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else if question.isDelivering == true {
            Label("Antwort angekommen · wartet auf freie Eingabe", systemImage: "hourglass")
                .font(.footnote.weight(.semibold))
        }
    }

    private var ask: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(question.cardKind(isPermission: isPermission)).font(.caption2.weight(.bold)).kerning(0.6)
                .textCase(.uppercase).opacity(0.78)
            if question.hasReadableAsk {
                MarkdownText(question.ask)
                    .font(style == .hero ? .signal(.title2, .heavy) : .signal(.headline, .heavy)).lineLimit(6)
            } else {
                Text(question.unreadableAskNote).font(.subheadline)
            }
            if question.kind == .goalWait, question.asksToClearGoal {
                Label("Bittet, das Ziel mit „/goal clear“ zu beenden · am Mac im Terminal", systemImage: "flag.slash")
                    .font(.footnote)
            }
        }
    }

    /// What does not answer the question: put it off, look at its session, or take it off this iPhone.
    private var footer: some View {
        HStack(spacing: 0) {
            footerButton("Später", identifier: "question.later") { commands.hide(question, done: false) }
                .accessibilityHint("Blendet diese Rückfrage für 30 Minuten aus.")
            Spacer(minLength: 8)
            if opensSession, sync.sessions[question.sessionID] != nil {
                footerButton("Session öffnen", identifier: "question.session") {
                    router.openedSessionID = question.sessionID
                }
                Spacer(minLength: 8)
            }
            footerButton("Erledigt", identifier: "question.dismiss") { commands.hide(question, done: true) }
                .accessibilityHint("Blendet diese Rückfrage auf diesem iPhone aus. Die Frage auf dem Mac bleibt offen.")
        }
        .padding(.vertical, -6)
    }

    private func footerButton(
        _ title: LocalizedStringKey, identifier: String, action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("\(identifier).\(question.questionID)")
    }

    private func confirm(_ action: CompanionCommand.Action) {
        var pending = PendingAction(action: action, questionID: question.questionID)
        pending.sessionID = question.sessionID
        pending.sessionTitle = question.project
        confirmation = pending
    }

    /// "Passt" goes out at once; "Noch kaputt" needs words and opens the sheet.
    private func judge() {
        chosen = String(localized: "Passt")
        Task {
            if await commands.sendBoardVerdict(question: question, fits: true, text: nil) == nil {
                chosen = nil
            }
        }
    }

    /// One tap, except what must not go on one: a permission keeps its card, a sensitive question
    /// asks for the device owner first and never goes out when nobody can be asked.
    private func choose(_ answer: QuickAnswer) {
        Task {
            if question.isSensitive == true {
                switch await DeviceOwnerCheck.run(reason: String(localized: "Antwort auf eine sensible Frage senden")) {
                case .confirmed: break
                case .declined: return
                case .unavailable: act(); return
                }
            }
            if isPermission {
                var pending = PendingAction(action: answer.action, questionID: question.questionID, text: answer.text)
                pending.sessionID = question.sessionID
                pending.sessionTitle = question.project
                pending.pageKey = answer.pageKey
                pending.displayText = answer.title
                confirmation = pending
                return
            }
            chosen = answer.title
            let sent = await commands.send(
                answer.action, questionID: question.questionID, sessionID: question.sessionID, text: answer.text,
                pageKey: answer.pageKey, label: answer.action.deliveryLabel(target: question.project),
            )
            if sent == nil {
                chosen = nil
            }
        }
    }
}

/// Whose question it is and how long it has waited. The age counts in minutes: seconds only made the card restless.
private struct QuestionCardHeader: View {
    let question: CompanionQuestion
    let style: QuestionCard.Style
    @Environment(CompanionSync.self) private var sync
    @Environment(\.dynamicTypeSize) private var typeSize

    private var subtitle: String? {
        if let number = question.boardIssueNumber {
            return String(localized: "Ticket \(number)")
        }
        return sync.sessions[question.sessionID]?.headline
    }

    var body: some View {
        let monogram = sync.monogram(for: question)
        HStack(spacing: 10) {
            Monogram(project: monogram.project, initial: monogram.initial, size: 34, isInverted: style == .hero)
            VStack(alignment: .leading, spacing: 1) {
                Text(question.project).font(.subheadline.weight(.bold)).compactLine()
                if let subtitle, subtitle != question.project {
                    Text(subtitle).font(.caption).opacity(0.78).compactLine()
                }
                // At accessibility sizes short number and age take their own line: beside the name they left no width.
                if typeSize.isAccessibilitySize {
                    HStack(spacing: 6) { shortIDBadge; age }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize {
                shortIDBadge
            }
            if question.isSensitive == true {
                Image(systemName: "exclamationmark.shield.fill").accessibilityLabel("Sensibel")
            }
            if !typeSize.isAccessibilitySize {
                age.lineLimit(1).fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Tabular monospaced short inbox number (`Q<n>`, TC#226 / TC#236), high contrast on hero hues and surfaces.
    @ViewBuilder private var shortIDBadge: some View {
        if let shortID = question.displayShortID {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            Text(verbatim: shortID).font(.caption.monospaced().weight(.bold)).monospacedDigit()
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(style == .hero ? Theme.onColor : Theme.paper)
                .background(shape.fill(style == .hero ? Theme.onColor.opacity(0.12) : Theme.surfaceRaised)
                    .overlay {
                        if style == .inline {
                            shape.strokeBorder(Theme.stroke, lineWidth: 1)
                        }
                    })
                .lineLimit(1).fixedSize().accessibilityLabel(String(localized: "Rückfrage \(shortID)"))
        }
    }

    private var age: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(question.askedAt.age(at: context.date)).font(.caption.weight(.semibold)).opacity(0.78)
        }
    }
}

private struct CardBackground: ViewModifier {
    let style: QuestionCard.Style
    let hue: Color

    func body(content: Content) -> some View {
        switch style {
        case .hero:
            content.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(hue))
        case .inline: content.surfaceCard(tint: hue)
        }
    }
}

extension Date {
    /// "vor 2 Min.", "vor 3 Std.": a question's age without seconds.
    func age(at now: Date = Date()) -> String {
        let minute = min(self, now.addingTimeInterval(-60))
        return minute.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

extension CompanionQuestion {
    /// The card ends after a few lines; a decision must not rest on what is left of the question.
    var isCutOffOnTheCard: Bool {
        context != nil || ask.count > 120
    }

    /// What the user is asked to do, in one word above the question.
    func cardKind(isPermission: Bool = false) -> String {
        if acceptsBoardVerdict {
            return String(localized: "Bitte prüfen")
        }
        if acceptsDecision || isPermission {
            return String(localized: "Freigabe")
        }
        return switch kind {
        case .dialog: String(localized: "Entscheidung")
        case .goalWait: String(localized: "Ziel wartet")
        case .delegation: String(localized: "Freigabe")
        case .question, nil: String(localized: (textOptions ?? []).isEmpty ? "Rückfrage" : "Entscheidung")
        }
    }
}
