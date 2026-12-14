import CompanionAPI
import SwiftUI

/// A paused goal in the answer sheet. Resuming is the calm default, not a red primary action, as on
/// the Mac. When the session itself asks for `/goal clear`, the sheet says so: the phone has no
/// command to end a goal, so that stays in the session's terminal on the Mac.
struct GoalWaitSection: View {
    let question: CompanionQuestion
    let resume: () -> Void

    var body: some View {
        Section {
            if question.asksToClearGoal {
                Label("""
                Die Session bittet, ihr Ziel mit „/goal clear“ zu beenden. \
                Das geht nur am Mac im Terminal der Session.
                """, systemImage: "flag.slash")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button("Ziel fortsetzen", systemImage: "play") { resume() }
                .buttonStyle(.bordered).tint(.secondary).foregroundStyle(.primary)
        }
    }
}

/// The open question when only a fragment of it arrived ("• Wo"): the card names it and leads to
/// the session instead of showing the fragment as if it were the question.
struct TerminalQuestionRow: View {
    let question: CompanionQuestion
    /// Inside the session itself there is nowhere further to go.
    var showsOpen = true
    @Environment(CompanionRouter.self) private var router

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(question.unreadableAskNote, systemImage: "terminal")
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if showsOpen {
                Button("Frage im Terminal öffnen", systemImage: "arrow.up.right.square") {
                    router.openedSessionID = question.sessionID
                }
                .buttonStyle(.bordered).font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("question.openTerminal.\(question.questionID)")
            }
        }
    }
}

extension CompanionQuestion {
    /// What stands in for a question whose text did not arrive readably.
    var unreadableAskNote: String {
        kind == .dialog
            ? String(localized: "Im Terminal wartet eine Auswahl; ihr Text kam nicht vollständig an.")
            : String(localized: "Im Terminal ist eine Frage offen; ihr Text kam nicht vollständig an.")
    }

    /// Something to pick or type here; otherwise only the terminal can answer a fragment.
    var isAnswerableHere: Bool {
        offersChoices || !(textOptions ?? []).isEmpty || acceptsDecision || kind == .goalWait || acceptsBoardVerdict
    }
}
