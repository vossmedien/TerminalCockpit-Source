import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Floating questions, so nothing has to be watched constantly: one card open, the others stacked
/// below it as one line each, opened with a click.
struct CockpitQuestionPopups: View {
    let center: CockpitQuestionCenter
    let answer: (CockpitQuestion, String) -> Void
    let open: (CockpitQuestion) -> Void
    var choose: (CockpitQuestion, TerminalChoice) -> Bool = { _, _ in false }
    /// The orchestration dashboard lists every question and approval itself under "Braucht dich".
    var hidesCoordinatorQuestions = false
    /// Submits a comma-separated batch answer (`Q33 ja, Q35 A`; TC#233); nil uses `submitLocally` on `batchDesk`.
    var submitBatch: (@MainActor (String) async -> InboxBatchAnswerResult)?
    var batchDesk = InboxDecisionDesk(inbox: .standard)

    @State private var marks = CockpitQuestionStackMarks()
    @State private var expandedID: String?
    @State private var hasBatchReceipt = false

    private var shown: [CockpitQuestion] {
        guard !hidesCoordinatorQuestions else { return [] }
        let items = marks.shown(center: center)
        return marks.frozen == nil ? CockpitQuestionShortIDs.shared.sorted(items) : items
    }

    /// The questions shown when the user folded the stack away; a question not among them unfolds it again,
    /// so the stack covers no tiles while nothing new asks (16.11.2026: five cards stood over the tiles).
    @State private var collapsedIDs: Set<String>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shown = shown
        let expanded = shown.first { $0.id == expandedID } ?? shown.first
        let rest = CockpitQuestionGroup.groups(shown.filter { $0.id != expanded?.id })
        let collapsed = collapsedIDs.map { Set(shown.map(\.id)).isSubset(of: $0) } ?? false
        VStack(alignment: .trailing, spacing: CockpitNoticeLayout.spacing) {
            if !shown.isEmpty {
                CockpitQuestionStackHeader(count: shown.count, collapsed: collapsed) {
                    collapsedIDs = collapsed ? nil : Set(shown.map(\.id))
                    if !collapsed {
                        hasBatchReceipt = false
                    }
                }
            }
            if !collapsed {
                if !shown.isEmpty, shown.count >= 2 || hasBatchReceipt {
                    CockpitInboxBatchAnswerBar(desk: batchDesk) { raw in
                        hasBatchReceipt = true
                        if let submitBatch {
                            return await submitBatch(raw)
                        }
                        return await CockpitInboxBatchAnswerBar.submitLocally(raw, desk: batchDesk)
                    }
                }
                if let expanded {
                    card(expanded)
                }
                ForEach(rest.prefix(Self.rowLimit)) { group in
                    let question = group.first
                    CockpitNoticeRow(rank: .decision, title: question.asker, detail: Self.rowDetail(of: question)) {
                        expandedID = question.id
                    }
                    .overlay(alignment: .trailing) {
                        if group.count > 1 {
                            CockpitQuestionGroupCount(count: group.count).padding(.trailing, 32)
                        }
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                if rest.count > Self.rowLimit {
                    CockpitNoticeOverflowButton(
                        String(localized: "+\(rest.count - Self.rowLimit) weitere Rückfragen", bundle: .main),
                    ) { expandedID = rest[Self.rowLimit].id }
                }
            }
            if !hidesCoordinatorQuestions, !center.snoozed.isEmpty {
                CockpitSnoozedQuestionsGroup(snoozed: center.snoozed) { marks.bringBack($0, in: center) }
            }
        }
        .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: shown.map(\.id))
        .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: collapsed)
        // Every new question, also one that arrives as a row or behind the count, is heard once.
        .onChange(of: shown.map(\.id), initial: true) {
            for question in shown {
                let text = question.presentedText
                CockpitNoticeRank.decision.announce(question.asker + ", " + (text.status ?? text.ask), id: question.id)
            }
        }
        .onChange(of: shown.isEmpty) { _, empty in
            if empty {
                hasBatchReceipt = false
            }
        }
        .onHover { hovering in
            if hovering {
                marks.pointerEntered(center)
            } else {
                marks.pointerLeft()
            }
        }
        .padding(CockpitNoticeLayout.inset)
    }

    /// Rows under the open card before the count of the rest.
    static let rowLimit = 3

    static func rowTitle(for question: CockpitQuestion) -> String {
        guard let shortID = CockpitQuestionShortIDs.shared.label(for: question.id) else {
            return question.asker
        }
        return "\(shortID) · \(question.asker)"
    }

    static func firstLine(of question: CockpitQuestion) -> String {
        let ask = question.presentedText.ask
        let line = ask.split(whereSeparator: \.isNewline).first.map(String.init) ?? ask
        return CockpitStallDiagnostics.questionRowBodies.counted(line)
    }

    @MainActor
    static func rowDetail(of question: CockpitQuestion) -> String {
        let meta = [
            CockpitQuestionShortIDs.shared.label(for: question.id),
            InboxImpact.impactLabel(for: CockpitQuestionShortIDs.shared.blockedCount(for: question.id)),
        ].compactMap(\.self)
        let line = firstLine(of: question)
        return meta.isEmpty ? line : (meta + [line]).joined(separator: " · ")
    }

    private func card(_ question: CockpitQuestion) -> some View {
        CockpitQuestionCard(
            question: question,
            unsent: center.undelivered[question.id],
            answer: {
                marks.answered(question)
                answer(question, $0)
            },
            open: { open(question) },
            snooze: { marks.snooze(question, for: $0, in: center) },
            choose: { choice in
                let handled = choose(question, choice)
                if handled, question.route == .terminal, !choice.isCheckbox,
                   choice.number != TerminalChoice.advance.number, !question.dialogContinues {
                    marks.answered(question)
                }
                return handled
            },
        )
        .id(question.id)
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }
}

/// What the stack keeps itself while the pointer is over the cards; forgotten once it leaves them. A card
/// put off leaves through the center alone (`isPresentationSnoozed`), and one put off when the cards froze
/// joins them again at the end once it comes back: hidden by a mark of its own and missing from the frozen
/// cards, it stayed away after "Zurückholen" or its return until the pointer left the stack, which an
/// accessibility press or a click that stays over the stack never does (#161, build 2014).
@MainActor
struct CockpitQuestionStackMarks {
    /// Answered here: it leaves at once, the user expects that move; words that did not go out keep it.
    private(set) var settled: Set<String> = []
    /// The cards under the pointer keep their places: a refresh that removes or re-keys one would slide
    /// the next card under a click aimed at it. Their content stays current, though: a frozen card kept
    /// a dialog's first page while the terminal was on the next one, and its presses did not go out.
    private(set) var frozen: [CockpitQuestion]?
    /// What was put off when the cards froze: coming back meanwhile, it joins them at the end.
    private var frozenSnoozed: Set<String> = []

    mutating func answered(_ question: CockpitQuestion) {
        // A dialog page with more to come stays: its next page or review shows on this card.
        if !question.dialogContinues {
            settled.insert(question.id)
        }
    }

    func snooze(
        _ question: CockpitQuestion, for option: InboxSnoozeOption, in center: CockpitQuestionCenter,
        now: Date = Date(),
    ) {
        center.snooze(question, for: option, now: now)
    }

    func bringBack(_ question: CockpitQuestion, in center: CockpitQuestionCenter, now: Date = Date()) {
        center.unsnooze(question, now: now)
    }

    mutating func pointerEntered(_ center: CockpitQuestionCenter) {
        frozen = center.questions
        frozenSnoozed = Set(center.snoozed.map(\.id))
    }

    mutating func pointerLeft() {
        settled = []
        frozen = nil
        frozenSnoozed = []
    }

    /// The cards in their order: the frozen ones with their current content, then those come back since.
    func listed(_ center: CockpitQuestionCenter) -> [CockpitQuestion] {
        let current = center.questions
        guard let frozen else { return current }
        let kept = Set(frozen.map(\.id))
        return frozen.map { old in current.first { $0.id == old.id } ?? old }
            + current.filter { frozenSnoozed.contains($0.id) && !kept.contains($0.id) }
    }

    /// The cards the stack shows.
    func shown(center: CockpitQuestionCenter, now: Date = Date()) -> [CockpitQuestion] {
        listed(center).filter {
            !center.isDelivering($0.id) && !center.wasAnswered($0, now: now)
                && !center.isPresentationSnoozed($0, now: now)
                && (!settled.contains($0.id) || center.undelivered[$0.id] != nil)
        }
    }
}

/// The stack's head: how many wait, and folding the stack away or back.
private struct CockpitQuestionStackHeader: View {
    let count: Int
    let collapsed: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: CockpitSpacing.small) {
            Circle().fill(CockpitSignal.action).frame(width: 8, height: 8)
            Text(String(localized: "\(count) warten auf dich", bundle: .main))
                .font(.cockpitSignal(.callout, .heavy)).monospacedDigit().foregroundStyle(CockpitSignal.paper)
            Button(
                collapsed
                    ? String(localized: "Zeigen", bundle: .main)
                    : String(localized: "Einklappen", bundle: .main),
                action: toggle,
            )
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .font(.caption)
            .help(collapsed
                ? String(localized: "Rückfragen wieder zeigen", bundle: .main)
                : String(localized: "Rückfragen einklappen, bis eine neue kommt", bundle: .main))
        }
        .padding(.leading, CockpitSpacing.medium)
        .padding(.trailing, CockpitSpacing.xSmall)
        .padding(.vertical, CockpitSpacing.xSmall)
        .background(Capsule().fill(CockpitSignal.surface))
        .overlay(Capsule().strokeBorder(CockpitSignal.stroke))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Rückfragen", bundle: .main))
    }
}
