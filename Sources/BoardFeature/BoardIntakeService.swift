import CoreDomain
import Foundation

public enum BoardIntakeOutcome: Equatable, Sendable {
    /// A new issue in „Eingang“. `maskedSecrets`: matches were replaced in the issue text.
    case created(BoardIssueReference, maskedSecrets: Bool)
    /// An open issue already names the concern: the words went there as a comment.
    case commented(BoardIssueReference)
    /// A finished issue names it: reopened with the label and the words as a comment.
    case reopened(BoardIssueReference)
}

/// Capture → issue (board plan §5.2). Mac and iPhone commands both end here, so a task enters the board
/// one way: draft with the verbatim wording, duplicate search, then comment, reopen or create.
public struct BoardIntakeService: Sendable {
    private let board: any BoardIntakePort
    private let intakeRepository: String
    private let allowedRepositories: Set<String>

    public init(board: any BoardIntakePort, intakeRepository: String, allowedRepositories: Set<String>) {
        self.board = board
        self.intakeRepository = intakeRepository
        self.allowedRepositories = allowedRepositories
    }

    /// `repository` nil means the intake repository (project assignment follows there).
    public func capture(
        text: String, repository: String? = nil, source: BoardIntakeSource,
    ) async throws -> BoardIntakeOutcome {
        let draft = try BoardIntake.draft(
            text: text, repository: repository, intakeRepository: intakeRepository,
            allowed: allowedRepositories, source: source,
        )
        let existing = try await board.items()
        let repositories = Array(Set([draft.repository, intakeRepository]))
        if let match = BoardIntake.duplicate(of: draft.title, in: existing, repositories: repositories) {
            let comment = BoardIntake.repeatedReport(wording: draft.wording, source: source)
            if match.column.isDone {
                let note = "Erneut gemeldet:\n\n" + BoardIntake.quote(draft.wording)
                try await BoardWorkflow(board: board).reopen(match.reference, note: note)
                return .reopened(match.reference)
            }
            try await board.comment(on: match.reference, text: comment)
            return .commented(match.reference)
        }
        let reference = try await board.createIssue(repository: draft.repository, title: draft.title, body: draft.body)
        return .created(reference, maskedSecrets: draft.maskedSecrets)
    }

    /// The question to the user (plan §5.2 step 4): a bundled comment, the label and „Wartet auf dich“.
    /// Returns false when there is nothing to ask.
    @discardableResult
    public func ask(_ reference: BoardIssueReference, questions: [String]) async throws -> Bool {
        guard let text = BoardIntake.clarification(questions: questions) else { return false }
        try await board.comment(on: reference, text: text)
        _ = try await BoardWorkflow(board: board).update(reference) { current in
            var next = current
            next.column = .wartetAufDich
            next.labels.insert(BoardIntakeLabel.clarification)
            return next == current ? nil : next
        }
        return true
    }
}
