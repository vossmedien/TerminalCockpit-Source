import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Options as buttons, one per line with its key: a terminal's selection (pressing types its
/// number there) or the options a question lists in its text (pressing answers with the option).
struct ChoiceButtons: View {
    struct Item: Hashable {
        let key: String
        let label: String
        /// The option's description, where the CLI gave one.
        var detail: String?
    }

    let title: String
    let items: [Item]
    /// Returns whether the choice went out; a terminal that shows another page takes no key.
    let choose: (Int) -> Bool
    /// The option just sent: marked, the others held back until the session moves on.
    @State private var chosen: Int?
    @State private var refused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(chosen == nil ? title : String(localized: "Gesendet, wartet auf die Session …", bundle: .main))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if refused {
                Label(
                    String(
                        localized: "Nicht gedrückt: Im Terminal steht inzwischen eine andere Auswahl.",
                        bundle: .main,
                    ),
                    systemImage: "exclamationmark.triangle",
                )
                .font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
            ForEach(Array(items.enumerated()), id: \.element) { index, item in
                Button {
                    refused = !choose(index)
                    chosen = refused ? nil : index
                } label: {
                    ChoiceRow(item: item, isChosen: chosen == index)
                }
                .buttonStyle(ChoiceRowStyle(isChosen: chosen == index))
                .disabled(chosen != nil)
                .accessibilityLabel(String(localized: "Auswahl \(item.key): \(item.label)", bundle: .main))
            }
        }
        // A dialog with several parts moved on: its next options are free at once.
        .onChange(of: items) {
            chosen = nil
            refused = false
        }
        // A session that ignored the key keeps its question; offer the options again.
        .task(id: chosen) {
            guard chosen != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            chosen = nil
        }
    }
}

private struct ChoiceRow: View {
    let item: ChoiceButtons.Item
    let isChosen: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: item.key).font(.caption.monospacedDigit().weight(.bold))
                .frame(minWidth: 18, minHeight: 18)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.label).font(.callout)
                if let detail = item.detail {
                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            if isChosen {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(CockpitSignal.action)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

/// A full-width row instead of a bordered push button: long labels wrap instead of being cut.
private struct ChoiceRowStyle: ButtonStyle {
    let isChosen: Bool

    func makeBody(configuration: Configuration) -> some View {
        ChoiceRowChrome(label: configuration.label, isPressed: configuration.isPressed, isChosen: isChosen)
    }
}

private struct ChoiceRowChrome<Label: View>: View {
    let label: Label
    let isPressed: Bool
    let isChosen: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        label
            .background(shape.fill(isChosen ? CockpitSignal.action.opacity(0.18)
                    : CockpitSignal.surfaceRaised.opacity(isPressed ? 1 : isHovered ? 0.85 : 0.6)))
            .overlay(shape.strokeBorder(isChosen ? CockpitSignal.action : CockpitSignal.stroke))
            .opacity(isEnabled || isChosen ? 1 : 0.45)
            .onHover { isHovered = $0 }
    }
}

/// How a question card offers its answers: the terminal's selection first, then the options
/// its text lists, otherwise nothing and the card shows its answer field.
struct QuestionChoices: View {
    let question: CockpitQuestion
    let chooseInTerminal: (TerminalChoice) -> Bool
    let answer: (String) -> Void
    @Environment(\.questionDialogSubmit) private var submitDialog

    /// Above the coordinator's suggested answers, so they do not pass for the session's own options.
    nonisolated static var suggestionTitle: String {
        String(localized: "Vorschlag – Antwort wählen", bundle: .main)
    }

    nonisolated static func hasChoices(_ question: CockpitQuestion) -> Bool {
        !question.choices.isEmpty || !question.textChoices.isEmpty
    }

    private var dialogStart: Int? {
        // Observe the hook table so a hook arriving or ending updates the card's start page (TC#288).
        _ = ClaudePermissionApprovals.shared.pending[question.sessionID]
        return question.wholeDialogStart
    }

    var body: some View {
        if let submitDialog, let dialog = question.dialog, let start = dialogStart {
            QuestionDialogForm(id: question.id, dialog: dialog, start: start) { await submitDialog.submit(question, $0)
            }
            .id("\(question.id)|\(start)")
        } else if !question.choices.isEmpty {
            ChoiceButtons(
                title: question.dialogTitle ?? question.readableChoicePrompt
                    ?? String(localized: "Im Terminal wählen", bundle: .main),
                items: question.choices.map {
                    .init(key: "\($0.number)", label: $0.label, detail: question.detail(of: $0))
                },
            ) { chooseInTerminal(question.choices[$0]) }
        } else if !question.textChoices.isEmpty {
            ChoiceButtons(
                title: question.showsSuggestedChoices
                    ? Self.suggestionTitle : String(localized: "Antwort wählen", bundle: .main),
                items: question.textChoices.map { .init(key: $0.key, label: $0.label, detail: $0.detail) },
            ) { index in
                answer(question.textChoices[index].answer)
                return true
            }
        }
    }
}
