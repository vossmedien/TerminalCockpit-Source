import CodexAPI
import CoreDomain
import Foundation

actor ScaleSessionSource: CodexSessionSource {
    nonisolated let account = CodexAccountDescriptor(
        id: AccountID(rawValue: UUID(uuidString: "31000000-0000-0000-0000-000000000100") ?? UUID()),
        name: "Scale Fixture",
    )
    private let workingDirectory: String

    init(workingDirectory: String) {
        self.workingDirectory = workingDirectory
    }

    func listSessions(cursor: String?, archived: Bool, limit: Int) -> CodexSessionPage {
        guard !archived else { return CodexSessionPage(sessions: [], nextCursor: nil) }
        let offset = cursor.flatMap(Int.init) ?? 0
        let upperBound = min(100, offset + limit)
        let records = (offset ..< upperBound).map(record)
        return CodexSessionPage(
            sessions: records,
            nextCursor: upperBound < 100 ? String(upperBound) : nil,
        )
    }

    private func record(index: Int) -> CodexSessionRecord {
        CodexSessionRecord(
            threadID: "scale-\(index)",
            workingDirectory: workingDirectory,
            name: "Scale Session \(index)",
            preview: "Reference-only benchmark",
            status: index == 0 ? .active : .idle,
            modelProvider: "openai",
            branch: "main",
            createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(index)),
            archived: false,
        )
    }
}
