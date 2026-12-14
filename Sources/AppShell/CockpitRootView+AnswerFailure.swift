import Foundation

extension CockpitRootView {
    /// The user started a turn in the tile after the question came: it is answered there, and the
    /// waiting answer from a card or the iPhone must not be typed on top. Read only: a question the
    /// Cockpit never noted counts as not answered. The same words asked again are another instance.
    func answeredInTile(_ question: CockpitQuestion) -> Bool {
        // A failed delegation's card: the refusal typed into the tile is no answer to it.
        guard question.origin != .delegation, let asked = questionAskedAt(question) else { return false }
        // An owed question's session went on with a turn that was not the user's: only their own counts.
        let monitor = ClaudeActivityMonitor.shared, session = question.sessionID
        let turn = questionCenter.isOwed(question) ? userAnsweredAt(session) : monitor.latestUserTurn[session]
        return turn.map { $0 > asked } ?? false
    }

    /// The check before every attempt and Return: still the same question, and not answered in the
    /// tile. Once this very answer is pasted, the next user turn is its own and does not count.
    func answerStillWanted(
        _ question: CockpitQuestion, text: String, samePage: Bool = true, answeredThere: CockpitAnsweredThere,
    ) -> () -> Bool {
        let center = questionCenter
        return { [self] in
            if samePage, center.question(id: question.id).map({ $0.choicePrompt == question.choicePrompt }) != true {
                return false
            }
            guard ClaudeUnsentMessages.pending[question.sessionID] != text else { return true }
            if answeredInTile(question) {
                answeredThere.value = true
                return false
            }
            return true
        }
    }

    /// Notes why typing an answer failed; an answer no longer wanted is no error. The draft is read
    /// without dim text: Claude's grey prompt suggestion is nobody's unsent text.
    func noteAnswerFailure(_ question: CockpitQuestion, _ error: Error, answeredThere: Bool = false) {
        let draft = runtimeStore.runtime(for: question.sessionID)
            .flatMap { ClaudeInputBox.draft(in: $0.lifecycle.liveInputScreenText) }
        let reason = String(describing: type(of: error))
        let project = question.project
        let length = draft?.count ?? 0
        CockpitOrchestrationLog.logger.error("""
        typing the answer into \(project, privacy: .public) failed: \(reason, privacy: .public), \
        draft \(length, privacy: .public) chars
        """)
        if error is SessionInputNotWanted {
            let text = answeredThere
                ? CockpitQuestionDelivery.answeredInTileText : CockpitQuestionDelivery.questionChangedText
            CockpitQuestionDelivery.note(question: question.id, text, .handled)
        } else {
            let unsent = error is ClaudeUserTypingError || error is SessionInputNotReady || error is CockpitTypingBusy
            CockpitQuestionDelivery.note(
                question: question.id, Self.answerFailure(error, draft: draft), unsent ? .unsent : .failed,
            )
        }
    }

    /// The reason an answer did not go in, as the iPhone shows it. `draft` is what the user typed
    /// into the input line (read without Claude's dim suggestion); its text stays on the Mac, only
    /// its length is named.
    static func answerFailure(_ error: Error, draft: String?) -> String {
        switch error {
        case is ClaudeUserTypingError:
            if let draft {
                return String(
                    localized: """
                    Die Eingabezeile der Session war 5 Minuten lang nicht frei (dort standen \(draft.count) \
                    Zeichen). Bitte in der Session nachsehen und erneut senden.
                    """,
                    bundle: .main,
                )
            }
            return String(
                localized: """
                Am Mac wurde in die Session getippt; die Antwort hat 5 Minuten gewartet. Bitte erneut senden.
                """,
                bundle: .main,
            )
        case is ClaudeDialogOpenError:
            return String(
                localized: "In der Session ist eine Auswahl offen. Beantworte zuerst sie, dann diese Frage.",
                bundle: .main,
            )
        case is SessionInputNotReady, is CockpitTypingBusy:
            return String(
                localized: "Die Session war 5 Minuten lang nicht frei für eine Eingabe. Bitte erneut senden.",
                bundle: .main,
            )
        case is SessionInputNotWanted:
            return CockpitQuestionDelivery.questionChangedText
        case SessionCommandUIError.runtimeUnavailable:
            return String(localized: "Die Session läuft nicht mehr.", bundle: .main)
        default:
            return error.localizedDescription
        }
    }

    /// The user's own words to a declined delegation go along: "nimm lieber X" is an answer, not
    /// only a no (before, the phone's text was dropped and the session learned just "abgelehnt").
    static func declineWords(_ text: String) -> String {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !["nein", "no", "ablehnen"].contains(words.lowercased()) else { return "" }
        return " Er schreibt dazu: „\(words)“"
    }
}
