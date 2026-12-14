import CompanionAPI
import LocalAuthentication
import SwiftUI

/// The colours of a card's rows: on the project's colour (`hero`) the rows are ink, in a
/// conversation the first row takes the project's colour.
struct QuestionCardPalette {
    let text: Color
    let primaryFill: Color
    let primaryText: Color
    /// "Freigeben": coral where the row is ink, else the row's own text.
    let actionText: Color
    let quietFill: Color

    static let hero = QuestionCardPalette(
        text: Theme.onColor, primaryFill: Theme.onColor, primaryText: Theme.paperOnInk, actionText: Theme.action,
        quietFill: Theme.onColor.opacity(0.13),
    )

    static func inline(hue: Color) -> QuestionCardPalette {
        .init(
            text: Theme.paper, primaryFill: hue, primaryText: Theme.onColor, actionText: Theme.onColor,
            quietFill: Theme.surfaceRaised,
        )
    }
}

/// What answers the question on its card: options one below the other with their key, an approval,
/// a verdict, or the way into the sheet. After a tap the chosen row stays and the others leave, so
/// the card says what went out.
struct QuestionAnswerRows: View {
    let question: CompanionQuestion
    let palette: QuestionCardPalette
    let chosen: String?
    let act: () -> Void
    let decide: (CompanionCommand.Action) -> Void
    let choose: (QuickAnswer) -> Void
    let judge: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Two answers side by side; one below the other when the text is too large for half a card.
    private var pair: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }

    var body: some View {
        VStack(spacing: 8) {
            if let chosen {
                row(chosen, symbol: "checkmark", isPrimary: true, identifier: "chosen") {}
                    .allowsHitTesting(false)
            } else {
                open
            }
        }
    }

    @ViewBuilder private var open: some View {
        let quick = question.quickAnswers
        if question.acceptsDecision {
            pair {
                row(String(localized: "Freigeben"), isPrimary: true, isAction: true, identifier: "approve") {
                    decide(.approveDelegation)
                }
                row(String(localized: "Ablehnen"), isPrimary: false, identifier: "decline") {
                    decide(.declineDelegation)
                }
            }
        } else if question.acceptsBoardVerdict {
            pair {
                row(String(localized: "Passt"), isPrimary: true, identifier: "fits", action: judge)
                row(String(localized: "Noch kaputt"), isPrimary: false, identifier: "broken", action: act)
            }
        } else if !quick.isEmpty {
            // Only the one-tap answers wait for the answer on its way; reading and writing stay open.
            ForEach(Array(quick.enumerated()), id: \.offset) { index, answer in
                row(answer.title, key: answer.key, isPrimary: index == 0, identifier: "\(index)") { choose(answer) }
                    .disabled(question.isDelivering == true)
            }
            if question.acceptsTextAnswer {
                row(
                    String(localized: "Eigene Antwort schreiben"), symbol: "pencil", isPrimary: false,
                    identifier: "write", action: act,
                )
            } else if question.isCutOffOnTheCard {
                row(
                    String(localized: "Ganze Frage lesen"), symbol: "text.alignleft", isPrimary: false,
                    identifier: "read", action: act,
                )
            }
        } else if question.acceptsTextAnswer, question.kind != .goalWait, !question.offersChoices,
                  (question.textOptions ?? []).isEmpty {
            writeField
        } else {
            row(question.actionTitle, isPrimary: true, identifier: "write", action: act)
        }
    }

    /// Looks like the field it opens: the sheet has the keyboard, dictation and pictures.
    private var writeField: some View {
        Button(action: act) {
            HStack(spacing: 10) {
                Text("Antwort schreiben oder sprechen").font(.body).opacity(0.72)
                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                Image(systemName: "mic.fill").font(.subheadline.weight(.bold)).fixedSymbol()
                    .foregroundStyle(Theme.onColor).frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Theme.action))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(palette.primaryText)
            .padding(.leading, 16).padding(.trailing, 6).frame(minHeight: 52)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.primaryFill))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("question.write.\(question.questionID)")
    }

    private func row(
        _ title: String, key: String? = nil, symbol: String? = nil, isPrimary: Bool, isAction: Bool = false,
        identifier: String, action: @escaping () -> Void,
    ) -> some View {
        let tint = isPrimary ? palette.primaryText : palette.text
        return Button(action: action) {
            HStack(spacing: 12) {
                if let key {
                    Text(verbatim: key).font(.footnote.weight(.bold)).frame(minWidth: 24, minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.16)))
                        .accessibilityHidden(true)
                } else if let symbol {
                    Image(systemName: symbol).font(.subheadline.weight(.bold)).fixedSymbol().frame(width: 24)
                        .accessibilityHidden(true)
                }
                // The whole option, wrapped: three lines cut a lead's written-out options (TC#147).
                Text(verbatim: title).font(.body.weight(.bold)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: key == nil && symbol == nil ? .center : .leading)
            }
            .foregroundStyle(isAction ? palette.actionText : tint)
            .padding(.horizontal, 14).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 52)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isPrimary ? palette.primaryFill : palette.quietFill),
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(
            ["write", "read"].contains(identifier)
                ? "question.\(identifier).\(question.questionID)"
                : "question.option.\(question.questionID).\(identifier)",
        )
    }
}

/// An answer that fits on the card.
struct QuickAnswer: Equatable {
    /// What the terminal or the question calls it: "1", "ja".
    let key: String
    let title: String
    let action: CompanionCommand.Action
    let text: String
    let pageKey: String?
}

extension CompanionQuestion {
    /// At most four plain options. Several selections, details or more options need the sheet, and
    /// a dialog's option stays bound to the page it was shown on.
    var quickAnswers: [QuickAnswer] {
        if offersChoices {
            let choices = choices ?? []
            guard choices.count <= 4,
                  choices.allSatisfy({ !$0.label.hasPrefix("[") && $0.detail == nil }) else { return [] }
            let page = pageKey.map { Self.pageSeparator + $0 } ?? ""
            return choices.map {
                QuickAnswer(
                    key: "\($0.number)", title: $0.label, action: .chooseOption,
                    text: "\($0.number)" + page, pageKey: nil,
                )
            }
        }
        let options = textOptions ?? []
        guard options.count <= 4 else { return [] }
        return options.map {
            QuickAnswer(key: $0.key, title: $0.label, action: .answerQuestion, text: $0.answer, pageKey: pageKey)
        }
    }
}

enum DeviceOwnerCheck {
    enum Result {
        case confirmed, declined, unavailable
    }

    static func run(reason: String) async -> Result {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return .unavailable }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
                ? .confirmed : .declined
        } catch {
            return .declined
        }
    }
}
