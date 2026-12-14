import CompanionAPI
import SwiftUI

/// Answer or decide one question, whatever its kind: a terminal dialog's options are pressed on
/// the Mac, listed options and free text go back as the reply, a worker is approved or declined.
/// Nothing is sent without the explicit button.
struct AnswerSheet: View {
    let question: CompanionQuestion
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var picture = ComposerPictureState.none
    @State private var sentID: UUID?
    @State private var isSending = false
    @State private var showsContext = false
    @State private var sendFailed = false
    /// An option went out: the next page arrives as its own question, this one takes no second key.
    @State private var chosen = false
    @State private var dictation = DictationFinish()
    @FocusState private var isWriting: Bool

    var body: some View {
        NavigationStack {
            Form {
                questionSection
                if question.offersChoices {
                    Section(question.stepTitle ?? String(localized: "Auswählen")) {
                        ForEach(question.choices ?? [], id: \.number) { choice in
                            OptionButton(
                                key: choice.number == 0 ? "→" : "\(choice.number)", label: choice.label,
                                detail: choice.detail,
                            ) {
                                // Ticking a multi-select box leaves the page open for more.
                                chosen = !choice.label.hasPrefix("[")
                                send(
                                    .chooseOption,
                                    text: "\(choice.number)"
                                        + (question.pageKey.map { CompanionQuestion.pageSeparator + $0 } ?? ""),
                                )
                            }
                        }
                    }
                    .disabled(chosen)
                } else if let options = question.textOptions, !options.isEmpty {
                    Section(textOptionsTitle) {
                        ForEach(options, id: \.key) { option in
                            OptionButton(key: option.key, label: option.label) {
                                send(.answerQuestion, text: option.answer)
                            }
                        }
                    }
                }
                if question.kind == .goalWait {
                    GoalWaitSection(question: question) {
                        send(.answerQuestion, text: String(localized: "Ziel fortsetzen"))
                    }
                }
                if question.acceptsBoardVerdict {
                    BoardVerdictSection(question: question, isSending: isSending) { fits, note in
                        // Closed at once like any answer: the banner shows the delivery.
                        dismiss()
                        return await commands.sendBoardVerdict(question: question, fits: fits, text: note) != nil
                    }
                }
                if question.acceptsDecision {
                    Section {
                        Button("Freigeben", systemImage: "checkmark") { send(.approveDelegation) }
                        Button("Ablehnen", systemImage: "xmark", role: .destructive) { send(.declineDelegation) }
                    }
                }
                // No free text for a delegation: the Mac reads its words for a provider name and a
                // "ja", so "nein, Claude soll …" would approve it.
                if question.acceptsTextAnswer, !question.acceptsDecision {
                    AnswerTextSection(
                        title: hasOptions ? "Oder eigene Antwort" : "Deine Antwort", text: $text, picture: $picture,
                        isWriting: $isWriting, dictation: dictation,
                    )
                }
                outcomeSection
            }
            .signalList()
            .safeAreaInset(edge: .bottom) {
                if question.acceptsTextAnswer, !question.acceptsDecision {
                    VStack(spacing: 0) {
                        KeyboardDoneRow(isFocused: $isWriting)
                        AnswerSendButton(text: text, picture: picture, sendFailed: sendFailed, send: sendTyped)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
            }
            .disabled(isSending)
            // Closing now would not stop what is already on its way.
            .interactiveDismissDisabled(isSending)
            .scrollDismissesKeyboard(.interactively)
            // The hold ends when the Mac refused the choice or the next page came under this ID.
            .onChange(of: question.pageKey) { chosen = false }
            .onChange(of: refusedChoice) {
                if refusedChoice {
                    chosen = false
                }
            }
            .navigationTitle(question.kindTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Schließen") { dismiss() }.disabled(isSending)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Später (30 Min.)", systemImage: "clock") {
                            commands.hide(question, done: false)
                            dismiss()
                        }
                        Button("Erledigt – ausblenden", systemImage: "checkmark.circle") {
                            commands.hide(question, done: true)
                            dismiss()
                        }
                    } label: {
                        Label("Ausblenden", systemImage: "eye.slash")
                    }
                }
            }
        }
    }

    /// The Mac's coordinator suggested the options; the question named none itself.
    private var textOptionsTitle: LocalizedStringKey {
        question.textOptionsAreSuggestions == true ? "Vorschlag – Antwort wählen" : "Antwort wählen"
    }

    private var hasOptions: Bool {
        question.offersChoices || !(question.textOptions ?? []).isEmpty
    }

    private var refusedChoice: Bool {
        guard let sentID, let result = commands.result(for: sentID) else { return false }
        return result.outcome != .executed
    }

    private var questionSection: some View {
        Section {
            if question.isSensitive == true {
                Label(
                    "Sensibel: betrifft Zugangsdaten, Geld, Produktion oder Push",
                    systemImage: "exclamationmark.shield",
                )
                .font(.caption.weight(.semibold)).foregroundStyle(Theme.paper)
            }
            if question.hasReadableAsk {
                MarkdownText(question.ask).font(.body.weight(.medium)).textSelection(.enabled)
            } else {
                Text(question.unreadableAskNote).font(.body.weight(.medium)).foregroundStyle(.secondary)
            }
            if let context = question.context {
                DisclosureGroup("Ganze Frage lesen", isExpanded: $showsContext) {
                    MarkdownText(context).font(.callout).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(question.displayShortID.map { "\(question.project) · \($0)" } ?? question.project).monospacedDigit()
        }
    }

    @ViewBuilder private var outcomeSection: some View {
        if isSending || sentID != nil || sendFailed {
            Section {
                if isSending {
                    SendingLine()
                } else if let sentID {
                    CommandOutcomeLine(
                        result: commands.result(for: sentID), isPending: true,
                        isAccepted: question.isDelivering == true,
                    )
                }
                if sendFailed {
                    Label("Nicht gesendet – bitte erneut senden", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.paper)
                }
            }
        }
    }

    /// Blocks a second tap before anything is awaited: each send is a command of its own.
    private func sendTyped() {
        guard !isSending else { return }
        isSending = true
        Task {
            await dictation()
            await deliver(.answerQuestion, text: text, image: picture.jpeg)
        }
    }

    private func send(_ action: CompanionCommand.Action, text: String? = nil) {
        guard !isSending else { return }
        isSending = true
        Task { await deliver(action, text: text, image: nil) }
    }

    private func deliver(_ action: CompanionCommand.Action, text: String?, image: Data?) async {
        // The same check as on the card: this sheet must not be the way around it.
        if question.isSensitive == true,
           await DeviceOwnerCheck.run(reason: String(localized: "Antwort auf eine sensible Frage senden"))
           == .declined {
            chosen = false
            isSending = false
            return
        }
        sendFailed = false
        if action != .chooseOption {
            // Closed at once: the banner at the top shows "Wird gesendet …" and everything after,
            // and keeps the words with "Wiederholen" if the upload fails.
            dismiss()
        }
        // A typed answer belongs to the page it was written on; an option carries its page itself.
        sentID = await commands.send(
            action, questionID: question.questionID, sessionID: question.sessionID, text: text,
            imageData: image, pageKey: action == .answerQuestion ? question.pageKey : nil,
            label: action.deliveryLabel(target: question.project),
        )
        isSending = false
        sendFailed = sentID == nil
        if sendFailed {
            chosen = false
        }
    }
}

/// One option with its key, full width; long labels wrap.
struct OptionButton: View {
    let key: String
    let label: String
    var detail: String?
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(key).font(.callout.monospacedDigit().weight(.bold)).foregroundStyle(Theme.actionText)
                    .frame(minWidth: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).multilineTextAlignment(.leading)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .accessibilityLabel("Option \(key): \(label)" + (detail.map { ", \($0)" } ?? ""))
    }
}

/// The Markdown sessions write (bold, code, links), keeping line breaks; plain text if it fails.
struct MarkdownText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible,
        )
        Text((try? AttributedString(markdown: text, options: options)) ?? AttributedString(text))
    }
}

extension CompanionQuestion {
    var kindTitle: String {
        switch kind {
        case .dialog: String(localized: "Auswahl im Terminal")
        case .delegation: String(localized: "Delegation")
        case .goalWait: String(localized: "Ziel wartet")
        case .question, nil: String(localized: route == .delegation ? "Delegation" : "Rückfrage")
        }
    }

    var actionTitle: String {
        if acceptsBoardVerdict {
            return String(localized: "Passt oder noch kaputt")
        }
        return switch kind {
        case .dialog: String(localized: "Auswählen")
        case .delegation: String(localized: "Entscheiden")
        case .goalWait: String(localized: "Fortsetzen oder antworten")
        case .question, nil: String(localized: route == .delegation ? "Entscheiden" : "Antworten")
        }
    }
}
