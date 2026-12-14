import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Public helper intake/status only. Registration never accepts work, closes a Session or deletes.
public enum TaskArtifactCleanupCommand {
    public static let name = "task-artifact-cleanup"
    public static let usage = """
    TerminalCockpitMemoryServer task-artifact-cleanup --register <manifest.json>
    TerminalCockpitMemoryServer task-artifact-cleanup --status <original-task-UUID>
    TerminalCockpitMemoryServer task-artifact-cleanup --resume <original-task-UUID>
        --revision <receipt-revision> --artifacts <UUID[,UUID]>
    Registrierung ist keine Abnahme-/Liefer-/Löschfreigabe. Unknown wird nicht erneut gelöscht.
    Exit 0: physische Absenz belegt · 1: gehalten/Fehler/unknown · 2: ungültig · 3: wartet.
    """

    public static func run(_ arguments: [String], inbox: DelegationInbox = .standard) -> Int32 {
        do {
            let options = try options(arguments)
            let journal = TaskArtifactCleanupJournal(inbox: inbox)
            let receipt: TaskArtifactCleanupReceipt
            if let path = options["register"], options.count == 1 {
                let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
                guard data.count <= 65536 else { throw TaskArtifactCleanupError.invalid }
                let manifest = try JSONDecoder().decode(TaskArtifactCleanupManifest.self, from: data)
                receipt = try journal.register(manifest)
            } else if let value = options["status"], let id = UUID(uuidString: value), options.count == 1 {
                receipt = try journal.status(id)
            } else if let value = options["resume"], let id = UUID(uuidString: value), options.count == 3,
                      let number = options["revision"], let revision = UInt64(number),
                      let values = options["artifacts"] {
                let parts = values.split(separator: ",", omittingEmptySubsequences: false)
                let ids = parts.compactMap { UUID(uuidString: String($0)) }
                guard ids.count == parts.count,
                      Set(ids).count == ids.count else { throw TaskArtifactCleanupError.invalid }
                receipt = try journal.resume(id, artifacts: Set(ids), revision: revision)
            } else {
                throw TaskArtifactCleanupError.invalid
            }
            return try report(receipt)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n\(usage)\n".utf8))
            return 2
        }
    }

    private static func report(_ receipt: TaskArtifactCleanupReceipt) throws -> Int32 {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try String(bytes: encoder.encode(receipt), encoding: .utf8) else {
            throw TaskArtifactCleanupError.invalid
        }
        print(json)
        if receipt.objects.allSatisfy(\.phase.isAbsent) {
            return 0
        }
        if receipt.objects.contains(where: { [.held, .failed, .unknown].contains($0.phase) }) {
            return 1
        }
        return 3
    }

    private static func options(_ arguments: [String]) throws -> [String: String] {
        guard arguments.count.isMultiple(of: 2), arguments.count <= 6 else { throw TaskArtifactCleanupError.invalid }
        var result: [String: String] = [:]
        for index in stride(from: 0, to: arguments.count, by: 2) {
            guard arguments[index].hasPrefix("--") else { throw TaskArtifactCleanupError.invalid }
            let key = String(arguments[index].dropFirst(2))
            guard ["register", "status", "resume", "revision", "artifacts"].contains(key), result[key] == nil
            else { throw TaskArtifactCleanupError.invalid }
            result[key] = arguments[index + 1]
        }
        return result
    }
}
