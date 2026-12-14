import Foundation

/// Labels the intake owns (board plan §5.2): the question to the user rides on the issue as a comment
/// plus this label, next to the column „Wartet auf dich“.
public enum BoardIntakeLabel {
    public static let clarification = "rueckfrage"
}

/// What intake needs beyond `BoardPort`: listing the board for the duplicate rule and creating a new
/// issue in a repository of the allowlist (board plan §5.2). The GitHub adapter implements it; a
/// separate protocol keeps every other `BoardPort` conformer unchanged.
public protocol BoardIntakePort: BoardPort {
    /// All items of the board (allowlisted repositories only).
    func items() async throws -> [BoardItem]
    /// Creates the issue, puts it on the board in the column „Eingang“ and returns its reference.
    /// Refuses a repository outside the allowlist before any request.
    func createIssue(repository: String, title: String, body: String) async throws -> BoardIssueReference
}
