import Foundation

/// One task as Claude keeps it; the Cockpit maps it to its neutral checklist.
public struct ClaudeTask: Equatable, Sendable {
    public enum Status: Sendable {
        case pending, inProgress, completed
    }

    public let id: String
    public let subject: String
    public let activeForm: String?
    public let status: Status
    public let blockedBy: [String]
}

/// Claude Code's own task list, which it writes to `<config>/tasks/<session-id>/<id>.json`
/// (observed on 2.1.284: one file per task, `.lock` and `.highwatermark` beside them; the files
/// go some seconds after the last task was completed). Read only, never written.
public enum ClaudeTaskList {
    /// The CLI's own switch for its task tools; off for Opus 5.5 unless set.
    public static let enableVariable = "CLAUDE_CODE_ENABLE_TODO_TOOLS"

    /// Claude does not keep a list unasked; one sentence at launch makes it do so.
    public static let instruction = """
    Führe bei Aufgaben mit mehreren Schritten deine Aufgabenliste (TaskCreate, TaskUpdate): \
    lege die Schritte an und setze sie auf in_progress und completed, sobald sich das ändert.
    """

    struct Record: Decodable {
        let id: String
        let subject: String
        let activeForm: String?
        let status: String
        let blockedBy: [String]?
        let metadata: RecordMetadata?
    }

    struct RecordMetadata: Decodable {
        let isInternal: Bool?

        enum CodingKeys: String, CodingKey {
            case isInternal = "_internal"
        }
    }

    /// The tasks of one conversation in Claude's order and when they last changed, or `nil` when
    /// there are none (no folder, no task files).
    public static func read(sessionID: UUID, configurationDirectory: URL?) -> (tasks: [ClaudeTask], changedAt: Date)? {
        let base = configurationDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude")
        let folder = base.appending(path: "tasks/\(sessionID.uuidString.lowercased())", directoryHint: .isDirectory)
        return read(folder: folder)
    }

    static func read(folder: URL) -> (tasks: [ClaudeTask], changedAt: Date)? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
        )) ?? []
        var newest = Date.distantPast
        var items: [(order: Int, item: ClaudeTask)] = []
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix(".") {
            // A file being rewritten or broken drops only its own task.
            guard let data = try? Data(contentsOf: file), let item = Self.item(from: data) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            newest = max(newest, modified ?? .distantPast)
            items.append((Int(item.id) ?? Int.max, item))
        }
        guard !items.isEmpty else { return nil }
        let ordered = items.sorted { $0.order == $1.order ? $0.item.id < $1.item.id : $0.order < $1.order }
        return (ordered.map(\.item), newest)
    }

    /// One task file; deleted and internal tasks are none, an unknown status reads as pending.
    static func item(from data: Data) -> ClaudeTask? {
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              record.status != "deleted", record.metadata?.isInternal != true
        else { return nil }
        let status: ClaudeTask.Status = switch record.status {
        case "in_progress": .inProgress
        case "completed": .completed
        default: .pending
        }
        return .init(
            id: record.id, subject: record.subject, activeForm: record.activeForm, status: status,
            blockedBy: record.blockedBy ?? [],
        )
    }
}
