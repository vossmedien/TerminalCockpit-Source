import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

extension EnvironmentValues {
    /// Submits a whole dialog a card collected; set by the window that owns the sessions.
    @Entry var questionDialogSubmit: QuestionDialogSubmission?
}

struct QuestionDialogSubmission {
    let submit: @MainActor (CockpitQuestion, QuestionDialogAnswers) async -> Bool
}

/// Every open question of a declared dialog on one card: the questions below each other, each with its
/// options (and a text field where the step takes one), and one send button that is always there. It
/// sends once every question has an answer and says otherwise what is missing.
struct QuestionDialogForm: View {
    /// The question's identity: its answers and a failed send are kept by it, beyond this view.
    let id: String
    let dialog: QuestionDialog
    let start: Int
    /// Returns whether the dialog was submitted in the terminal.
    let submit: (QuestionDialogAnswers) async -> Bool
    @State private var isSending = false
    private var drafts: CockpitQuestionDrafts {
        .shared
    }

    private var answers: QuestionDialogAnswers {
        drafts.answers(for: id, start: start)
    }

    private var failed: Bool {
        drafts.failedDialogs.contains(id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Many questions scroll; the send button below stays in view.
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(dialog.steps.indices.dropFirst(start)), id: \.self) { index in
                        step(index)
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(isSending)
            footer
        }
    }

    private func update(_ change: (inout QuestionDialogAnswers) -> Void) {
        var collected = answers
        change(&collected)
        drafts.setAnswers(collected, for: id)
        drafts.clearFailure(id)
    }

    private func step(_ index: Int) -> some View {
        let step = dialog.steps[index]
        let answer = answers.answer(index)
        return VStack(alignment: .leading, spacing: 4) {
            Text(dialog.title(of: .step(index)))
                .font(.caption2.weight(.semibold)).foregroundStyle(CockpitSignal.secondary).textCase(.uppercase)
            Text(verbatim: step.question).font(.callout.weight(.medium)).foregroundStyle(CockpitSignal.paper)
                .fixedSize(horizontal: false, vertical: true)
            if step.multiSelect {
                Text(String(localized: "Mehrfachauswahl", bundle: .main))
                    .font(.caption2).foregroundStyle(CockpitSignal.secondary)
            }
            ForEach(step.options, id: \.label) { option in
                Button {
                    update { $0.choose(option.label, step: index, in: dialog) }
                } label: {
                    DialogOptionRow(
                        option: option, isSelected: answer.options.contains(option.label), isMulti: step.multiSelect,
                    )
                }
                .buttonStyle(CockpitRowButtonStyle())
            }
            if !step.multiSelect {
                TextField(
                    String(localized: "Eigene Antwort …", bundle: .main),
                    text: Binding(
                        get: { answers.answer(index).text },
                        set: { text in update { $0.type(text, step: index) } },
                    ),
                )
                .textFieldStyle(.roundedBorder)
            }
        }
    }

    private var footer: some View {
        let blocker = answers.blocker(in: dialog)
        let count = dialog.steps.count - start
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if failed {
                Label(
                    String(localized: "Nicht gesendet: Das Terminal zeigt etwas anderes. Bitte prüfen.", bundle: .main),
                    systemImage: "exclamationmark.triangle",
                )
                .font(.caption).foregroundStyle(CockpitSignal.actionText)
            } else if let blocker {
                Text(blocker).font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            Spacer(minLength: 4)
            Button(action: send) {
                Label(
                    isSending ? String(localized: "Wird gesendet …", bundle: .main)
                        : String(localized: "\(count) Antworten senden", bundle: .main),
                    systemImage: "paperplane.fill",
                )
            }
            .buttonStyle(CockpitSignalActionButtonStyle())
            .disabled(blocker != nil || isSending)
            .help(blocker ?? "")
            .keyboardShortcut(.return, modifiers: .command)
        }
    }

    private func send() {
        guard !isSending, answers.blocker(in: dialog) == nil else { return }
        isSending = true
        drafts.clearFailure(id)
        let collected = answers
        let id = id
        Task {
            let sent = await submit(collected)
            isSending = false
            CockpitQuestionDrafts.shared.noteDialogSend(id, sent: sent)
        }
    }
}

private struct DialogOptionRow: View {
    let option: QuestionDialog.Option
    let isSelected: Bool
    let isMulti: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(isSelected ? CockpitSignal.paper : CockpitSignal.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: option.label).font(.callout).foregroundStyle(CockpitSignal.paper)
                if let detail = option.detail, detail != option.label {
                    Text(verbatim: detail).font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: CockpitRadius.control, style: .continuous)
                .fill(CockpitSignal.surfaceRaised),
        )
        // A choice is no "your turn": it takes paper's outline, coral stays the send action's.
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: CockpitRadius.control, style: .continuous)
                    .strokeBorder(CockpitSignal.paper, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var symbol: String {
        switch (isMulti, isSelected) {
        case (true, true): "checkmark.square.fill"
        case (true, false): "square"
        case (false, true): "largecircle.fill.circle"
        case (false, false): "circle"
        }
    }
}
