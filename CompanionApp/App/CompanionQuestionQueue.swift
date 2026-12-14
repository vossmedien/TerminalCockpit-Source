import CompanionAPI
import Foundation

/// What "Jetzt" shows, in the order it shows it: first what one tap decides, then what needs words,
/// the newest first in each. A question about a board ticket that this iPhone cannot answer is kept
/// apart and does not count: it is answered as a comment in its issue.
struct QuestionQueue {
    /// Answerable on this iPhone.
    let here: [CompanionQuestion]
    /// Asked in a board issue; listed apart.
    let tickets: [CompanionQuestion]

    init(_ open: [CompanionQuestion]) {
        here = open.filter { !$0.isTicketQuestion }.sorted(by: Self.comesFirst)
        tickets = open.filter(\.isTicketQuestion).sorted { ($0.askedAt, $0.questionID) > ($1.askedAt, $1.questionID) }
    }

    var decisionCount: Int {
        here.count(where: \.isDecision)
    }

    /// The question in front: the one the user was on while it is open. When it left (answered,
    /// closed on the Mac), the one that took its place, so a new arrival never moves the card.
    func frontIndex(preferred questionID: String?, last index: Int) -> Int? {
        guard !here.isEmpty else { return nil }
        if let questionID, let found = here.firstIndex(where: { $0.questionID == questionID }) {
            return found
        }
        return min(max(index, 0), here.count - 1)
    }

    /// The identifier breaks a tie, so two questions of the same second keep their places.
    private static func comesFirst(_ one: CompanionQuestion, _ other: CompanionQuestion) -> Bool {
        if one.isDecision != other.isDecision {
            return one.isDecision
        }
        return (one.askedAt, one.questionID) > (other.askedAt, other.questionID)
    }
}

extension CompanionQuestion {
    /// One tap answers it: an approval, a terminal selection, listed options, a verdict, a paused goal.
    var isDecision: Bool {
        acceptsDecision || offersChoices || !(textOptions ?? []).isEmpty || acceptsBoardVerdict || kind == .goalWait
    }

    /// The issue on GitHub, from `owner/repo#123`.
    var boardIssueURL: URL? {
        guard let boardIssue, CompanionBoardVerdict(issue: boardIssue, fits: true).isValid,
              let hash = boardIssue.lastIndex(of: "#") else { return nil }
        return URL(
            string: "https://github.com/\(boardIssue[..<hash])/issues/\(boardIssue[boardIssue.index(after: hash)...])",
        )
    }

    /// `#123` of the board issue.
    var boardIssueNumber: String? {
        boardIssue.flatMap { issue in issue.lastIndex(of: "#").map { String(issue[$0...]) } }
    }
}

extension CompanionCommands {
    func questionQueue(now: Date = Date()) -> QuestionQueue {
        QuestionQueue(openQuestions(now: now))
    }
}
