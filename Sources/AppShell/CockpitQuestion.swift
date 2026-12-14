import CoreDomain
import Foundation

/// Something a session needs from the user, after the coordinator could not resolve it.
struct CockpitQuestion: Identifiable, Equatable {
    enum Route: Equatable {
        /// Answered through the coordinator's direct instruction path.
        case orchestration(OrchestrationTaskID)
        /// Typed into the session's own terminal.
        case terminal
        /// A nonblocking Codex question answered by its exact native question-item identity.
        case codexAsync(itemID: String)
        /// Needs the terminal itself (e.g. an approval dialog).
        case openOnly
        /// A worker the session asked for, waiting for the user's approval.
        case delegation(String)
        /// A Claude goal the Cockpit paused because the session only waited for the user.
        case goalWait
    }

    let sessionID: SessionID
    let project: String
    let question: String
    let route: Route
    /// The whole message the question came from, when `question` was cut for its preview: the card's
    /// "Ganze Frage lesen" and the iPhone read it in full, and the options it lists come from here.
    /// A cut preview kept a lead's numbered options out of the card and the iPhone (2.11.2026).
    var fullText: String?
    /// The selection the session's terminal shows right now, offered as buttons.
    var choices: [TerminalChoice] = []
    /// The lines the selection sits under (what is to be approved), for YOLO's guard.
    var choiceContext = ""
    /// The selection's own free-text option; a typed answer goes through it.
    var freeTextChoice: TerminalChoice?
    /// The part of the question the selection on screen asks, for dialogs with several parts.
    var choicePrompt: String?
    /// The dialog's steps as the CLI declared them; the screen says which one is open.
    var dialog: QuestionDialog?
    /// What the session wrote in the turn that opened its dialog, for YOLO's guard: the context a
    /// dialog's own words leave out, read from the transcript instead of the changing screen.
    var askingTurnText: String?
    /// Who asks, when the project does not say it: a chat's own title instead of "Chats" (ADR 0026).
    var askerLabel: String?
    /// When this instance of a question in the terminal began: the same words asked again after an
    /// answer are another instance (`CockpitQuestionInstance`). An answer races the coordinator's
    /// message against it, not against when the words were first seen.
    var askedAt: Date?
    /// A native provider event ID for this exact question. Nil means persistence must not infer one.
    var occurrenceID: String?
    /// The provider's current dialog page inside `occurrenceID`, where applicable.
    var dialogOccurrenceKey: String?
    /// Where the question was read when its route does not say it (`source`).
    var origin: CockpitQuestionSource?
    /// Native option text, kept exact for an async reply rather than parsed terminal keys.
    var nativeOptions: [String] = []

    /// Where the question comes from; each banner logs it, so a banner seen twice can be traced.
    var source: CockpitQuestionSource {
        if let origin {
            return origin
        }
        return switch route {
        case .orchestration: .orchestration
        case .terminal, .codexAsync: .turnEnd
        case .openOnly: .dialog
        case .delegation: .delegation
        case .goalWait: .goalWait
        }
    }

    /// The headline of the question's card, notification and iPhone entry.
    var asker: String {
        askerLabel ?? project
    }

    /// The screen prompt as shown to people, without stale words of an earlier frame; page keys and
    /// press checks keep the raw `choicePrompt`.
    var readableChoicePrompt: String? {
        TerminalChoiceStep.readablePrompt(choicePrompt, question: question)
    }

    /// Answers the coordinator suggested for this question (`OrchestrationSuggestedAnswers`).
    var suggestedOptions: [String] = []
    /// Jev's confident reading of what the question needs (yes/no, a choice, free text); it shapes the
    /// answers `QuestionDerivedChoices` reads from the words, never the options the question lists.
    var questionKind: DecisionCatalog.QuestionKind?

    /// What the question says, uncut: its own options are read from here, never from the preview.
    var completeText: String {
        fullText ?? question
    }

    /// Options the question lists in its own text, otherwise the coordinator's suggestions, otherwise
    /// derived answers read from its words (TC#147), otherwise standard answers (`standardChoices`); only
    /// where typed answers reach the session. Derived answers stand alone: no standard answers beside them.
    var textChoices: [TextChoice] {
        if showsSuggestedChoices {
            let offered = suggestedOptions.isEmpty ? derivedOptions : suggestedOptions
            return offered.enumerated().map {
                TextChoice(key: String($0.offset + 1), label: $0.element, nativeAnswer: $0.element)
            }
        }
        let listed = listedChoices
        return listed.isEmpty ? standardChoices : listed
    }

    /// What a question offers that lists no options, has none to derive and no selection on screen: never
    /// only a text field (user, 22.11.2026). A goal wait is answered by its own way (`goalWaitChoices`).
    private var standardChoices: [TextChoice] {
        guard choices.isEmpty else { return [] }
        return switch route {
        case .terminal, .orchestration: QuestionTextChoices.standardChoices(for: completeText)
        case .goalWait: QuestionTextChoices.goalWaitChoices()
        case .codexAsync, .openOnly, .delegation: []
        }
    }

    /// The offered answers are suggestions, not the question's own options: marked as such.
    var showsSuggestedChoices: Bool {
        guard choices.isEmpty else { return false }
        return switch route {
        case .terminal, .orchestration:
            listedChoices.isEmpty && (!suggestedOptions.isEmpty || !derivedOptions.isEmpty)
        case .goalWait: !suggestedOptions.isEmpty
        case .codexAsync, .openOnly, .delegation: false
        }
    }

    /// A prose question's own answers (yes/no, the alternatives it names), recommended first.
    private var derivedOptions: [String] {
        QuestionDerivedChoices.options(in: completeText, kind: questionKind)
    }

    private var listedChoices: [TextChoice] {
        switch route {
        case .codexAsync:
            return nativeOptions.enumerated().map {
                TextChoice(key: String($0.offset + 1), label: $0.element, nativeAnswer: $0.element)
            }
        case .terminal, .orchestration: return QuestionTextChoices.choices(in: completeText)
        case .openOnly:
            guard apiQuestionPageKey != nil, let dialog, case let .step(index)? = dialogPage,
                  !dialog.steps[index].multiSelect else { return [] }
            return dialog.steps[index].options.enumerated().map {
                TextChoice(
                    key: String($0.offset + 1), label: $0.element.label,
                    nativeAnswer: String($0.offset + 1), detail: $0.element.detail,
                )
            }
        case .delegation, .goalWait: return []
        }
    }

    var id: String {
        if case .codexAsync = route, let occurrenceID {
            return "\(sessionID.rawValue.uuidString)|\(occurrenceID)"
        }
        return "\(sessionID.rawValue.uuidString)|\(question)"
    }

    var routeName: String {
        switch route {
        case .orchestration: "orchestration"
        case .terminal: "terminal"
        case .codexAsync: "codex-async"
        case .openOnly: "dialog"
        case .delegation: "delegation"
        case .goalWait: "goal"
        }
    }
}

/// The reads a question comes from. One question of a session can come from several in turn: the
/// turn's end, then its dialog or the selection on screen, a hidden tile's list, then the live one.
enum CockpitQuestionSource: String {
    case turnEnd = "turn-end"
    case dialog
    case screenSelection = "screen selection"
    case hiddenList = "hidden list"
    case codexInput = "codex input"
    case codexApproval = "codex approval"
    case orchestration
    case goalWait = "goal wait"
    case delegation

    /// Reads of one kind of question. A question that gives way to one of another kind (the turn's end
    /// to its dialog, a question to the goal it paused) is the same situation read another way; one of
    /// the same kind after another (a turn's end after a turn's end) is a new question.
    var family: String {
        switch self {
        case .turnEnd, .codexInput: "input"
        case .dialog, .screenSelection, .hiddenList, .codexApproval: "terminal"
        case .orchestration, .goalWait, .delegation: rawValue
        }
    }
}

extension CockpitQuestion {
    struct OptionSeed: Equatable {
        let key: String
        let label: String
        let detail: String?
    }

    /// Derives the card's required fields and records every missing field so none is silently omitted.
    var cardFields: QuestionCardFields {
        let cleanContext = presentedText.ask.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitBinary = QuestionDerivedChoices.binaryConsequences(in: completeText)
        var impacts = cardOptionSeeds.map { QuestionDerivedChoices.optionImpact(from: $0, binary: explicitBinary) }
        let recommendation = QuestionDerivedChoices.resolveRecommendation(in: completeText, impacts: &impacts)
        let binary = explicitBinary ?? Self.derivedBinaryConsequences(from: impacts)
        let missing = Self.missingCardFields(
            context: cleanContext,
            hasVisibleOptions: hasVisibleCardOptions,
            recommendation: recommendation,
            binary: binary,
            impacts: impacts,
        )
        return .init(
            context: cleanContext.isEmpty ? nil : cleanContext,
            recommendation: recommendation,
            binaryConsequences: binary,
            optionImpacts: impacts,
            missingFields: missing,
        )
    }

    private var hasVisibleCardOptions: Bool {
        if case .delegation = route {
            return true
        }
        return !choices.isEmpty || !textChoices.isEmpty || (wholeDialogStart != nil && !dialogStepOptionSeeds.isEmpty)
    }

    private var cardOptionSeeds: [OptionSeed] {
        if !choices.isEmpty {
            return choices.map { .init(key: "\($0.number)", label: $0.label, detail: detail(of: $0)) }
        }
        if case .delegation = route {
            return [
                .init(key: "Ja", label: "Freigeben", detail: nil),
                .init(key: "Nein", label: "Ablehnen", detail: nil),
            ]
        }
        let isTextRoute = switch route {
        case .terminal, .orchestration: true
        case .codexAsync, .openOnly, .delegation, .goalWait: false
        }
        let usesGenericFallback = !showsSuggestedChoices && listedChoices.isEmpty
            && isTextRoute && !QuestionTextChoices.asksYesOrNo(completeText)
        if !textChoices.isEmpty, !usesGenericFallback {
            return textChoices.map { .init(key: $0.key, label: $0.label, detail: $0.detail) }
        }
        return dialogStepOptionSeeds
    }

    private var dialogStepOptionSeeds: [OptionSeed] {
        guard let dialog, case let .step(index)? = dialogPage else { return [] }
        return dialog.steps[index].options.enumerated().map {
            .init(key: String($0.offset + 1), label: $0.element.label, detail: $0.element.detail)
        }
    }

    private static func derivedBinaryConsequences(
        from impacts: [QuestionCardFields.OptionImpact],
    ) -> QuestionCardFields.BinaryConsequences? {
        guard impacts.count == 2,
              let yesOpt = impacts.first(where: { QuestionDerivedChoices.yesNoPolarity($0.label) == true }),
              let noOpt = impacts.first(where: { QuestionDerivedChoices.yesNoPolarity($0.label) == false }),
              yesOpt.consequence != nil || noOpt.consequence != nil else { return nil }
        return .init(ifYes: yesOpt.consequence, ifNo: noOpt.consequence)
    }

    private static func missingCardFields(
        context: String,
        hasVisibleOptions: Bool,
        recommendation: String?,
        binary: QuestionCardFields.BinaryConsequences?,
        impacts: [QuestionCardFields.OptionImpact],
    ) -> [QuestionCardFields.MissingField] {
        var missing: [QuestionCardFields.MissingField] = []
        if context.isEmpty {
            missing.append(.context)
        }
        if !hasVisibleOptions {
            missing.append(.options)
        }
        if recommendation == nil {
            missing.append(.recommendation)
        }
        let complete = binary?.isComplete ?? (!impacts.isEmpty && impacts.allSatisfy { $0.consequence != nil })
        if !complete {
            missing.append(.consequences)
        }
        return missing
    }
}
