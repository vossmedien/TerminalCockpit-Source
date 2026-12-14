import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// A question the orchestrator could not answer itself; the answer goes to the session.
struct OrchestrationOpenQuestionRow: View {
    let question: OrchestrationUserQuestion
    let controller: OrchestrationController
    @State private var answer = ""
    @State private var isSending = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            CockpitMarkdownView(question.question).font(.body)
            let options = asked.textChoices
            if !options.isEmpty {
                ChoiceButtons(
                    title: asked.showsSuggestedChoices
                        ? QuestionChoices.suggestionTitle : String(localized: "Antwort wählen", bundle: .main),
                    items: options.map { .init(key: $0.key, label: $0.label) },
                ) { index in
                    answer = options[index].answer
                    send()
                    return true
                }
            }
            CockpitReplyComposer(
                placeholder: String(localized: "Deine Antwort an die Session …", bundle: .main),
                text: $answer, isSending: isSending, send: send,
            )
        }
    }

    /// The question as a card sees it, with the coordinator's suggestions where it has no options.
    private var asked: CockpitQuestion {
        var card = CockpitQuestion(
            sessionID: question.sessionID, project: "", question: question.question,
            route: .orchestration(question.taskID),
        )
        card.askedAt = question.askedAt
        return card.suggesting(controller.suggestedAnswers[question.sessionID])
    }

    private func send() {
        let text = answer
        guard !isSending, text.nonEmptyTrimmed != nil else { return }
        isSending = true
        Task {
            await controller.answerUserQuestion(taskID: question.taskID, text: text)
            answer = ""
            isSending = false
        }
    }
}

/// An approval or input a session asked for outside the orchestrator.
struct OrchestrationRequestRow: View {
    let request: CockpitQuestion
    let answer: (String) -> Void
    let open: () -> Void
    var choose: (TerminalChoice) -> Bool = { _ in false }
    /// Off on the Agents page: its card shows the whole question and the page's composer takes the reply.
    var showsText = true
    var showsReply = true
    @State private var reply = ""

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            if showsText, request.wholeDialogStart == nil {
                CockpitQuestionBody(text: request.presentedText)
            }
            if !request.choices.isEmpty {
                QuestionChoices(question: request, chooseInTerminal: choose, answer: answer)
                if request.freeTextChoice != nil, request.wholeDialogStart == nil {
                    replyComposer
                }
                HStack { Spacer(); openButton }
            } else {
                QuestionChoices(question: request, chooseInTerminal: choose, answer: answer)
                routeControls
            }
        }
    }

    @ViewBuilder private var replyComposer: some View {
        if showsReply {
            CockpitReplyComposer(
                placeholder: String(localized: "Antwort schreiben …", bundle: .main), text: $reply,
            ) {
                guard let text = reply.nonEmptyTrimmed else { return }
                answer(text)
                reply = ""
            }
        }
    }

    /// Whether free text answers this request; then the Agents page's composer can take the reply.
    static func takesText(_ request: CockpitQuestion) -> Bool {
        guard request.wholeDialogStart == nil else { return false }
        if !request.choices.isEmpty {
            return request.freeTextChoice != nil
        }
        switch request.route {
        case .delegation: return false
        case .terminal, .orchestration, .goalWait, .codexAsync: return true
        case .openOnly: return request.freeTextChoice != nil
        }
    }

    @ViewBuilder
    private var routeControls: some View {
        switch request.route {
        case .delegation:
            HStack(spacing: CockpitSpacing.small) {
                Button(String(localized: "Freigeben", bundle: .main)) { answer("ja") }
                    .buttonStyle(CockpitSignalActionButtonStyle())
                Button(String(localized: "Ablehnen", bundle: .main), role: .destructive) { answer("nein") }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Spacer()
                openButton
            }
        case .terminal, .orchestration, .goalWait, .codexAsync:
            if request.route == .goalWait {
                Button(CockpitClaudeGoalWaits.resumeAnswer) { answer(CockpitClaudeGoalWaits.resumeAnswer) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            replyComposer
            HStack { Spacer(); openButton }
        case .openOnly:
            if request.freeTextChoice != nil {
                replyComposer
                HStack { Spacer(); openButton }
            } else {
                HStack {
                    Text(String(localized: "Nur im Terminal der Session zu beantworten.", bundle: .main))
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    Spacer()
                    Button(
                        String(localized: "Session öffnen", bundle: .main),
                        systemImage: "arrow.up.forward.app",
                        action: open,
                    )
                    .buttonStyle(CockpitSignalActionButtonStyle())
                }
            }
        }
    }

    private var openButton: some View {
        Button(String(localized: "Session öffnen", bundle: .main), systemImage: "arrow.up.forward.app", action: open)
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
    }
}

/// A proposal in "Suggest" mode: adopt it, adjust the instruction first, or dismiss it.
struct OrchestrationProposalRow: View {
    let decision: OrchestrationDecision
    let controller: OrchestrationController
    @State private var answer = ""
    @State private var isSending = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            CockpitMarkdownView(decision.reason).font(.callout).foregroundStyle(CockpitSignal.secondary)
            if !decision.proposal.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Auftrag an die Session", bundle: .main))
                        .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                    CockpitMarkdownView(decision.proposal).font(.callout)
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Capsule().fill(CockpitSignal.trackOff).frame(width: 2) }
            }
            HStack(alignment: .bottom, spacing: CockpitSpacing.small) {
                TextField(
                    String(localized: "Anweisung anpassen (optional) …", bundle: .main), text: $answer, axis: .vertical,
                )
                .lineLimit(1 ... 4).textFieldStyle(.plain)
                .padding(.horizontal, CockpitSpacing.xSmall).padding(.vertical, 4)
                .cockpitSignalTextField()
                .onSubmit(send)
                Button(String(localized: "Verwerfen", bundle: .main)) {
                    Task { await controller.dismiss(decision.actionID) }
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(
                    answer.isEmpty
                        ? String(localized: "Übernehmen", bundle: .main)
                        : String(localized: "Angepasst senden", bundle: .main),
                    action: send,
                )
                .buttonStyle(CockpitSignalActionButtonStyle()).disabled(isSending)
            }
        }
    }

    private func send() {
        guard !isSending else { return }
        isSending = true
        let text = answer
        Task {
            await controller.accept(decision.actionID, instruction: text)
            isSending = false
            answer = ""
        }
    }
}
