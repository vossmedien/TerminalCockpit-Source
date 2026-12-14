import Foundation
import MemoryFeature

/// Records the current hashes of the files a memory note covers. This is the only writer of the
/// `covers-stamp` block; the memory server itself stays read-only.
enum MemoryStampCommand {
    static let name = "memory-stamp"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer memory-stamp <note.md> [--repo <Projektordner>]
    Ohne --repo wird das Projekt aus <Projekt>/.codex/memories/... abgeleitet.
    Exit 0: gestempelt · 1: nicht stempelbar · 2: ungültig.
    """

    static func run(_ arguments: [String]) -> Int32 {
        var note: String?
        var repo: String?
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--repo", index + 1 < arguments.count, repo == nil {
                repo = arguments[index + 1]
                index += 2
            } else if note == nil, !arguments[index].hasPrefix("--") {
                note = arguments[index]
                index += 1
            } else {
                return fail("Ungültige Option: \(arguments[index])")
            }
        }
        guard let note else { return fail("Notiz fehlt") }
        let noteURL = URL(fileURLWithPath: note).standardizedFileURL.resolvingSymlinksInPath()
        guard let repository = repo.map({ URL(fileURLWithPath: $0, isDirectory: true) }) ?? derivedRepository(noteURL)
        else { return fail("Projektordner nicht ableitbar; --repo angeben") }
        do {
            let count = try MemoryCoversStamper.stamp(note: noteURL, repository: repository)
            print("Gestempelt: \(count) Dateien")
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    /// Walks up from the note to a `.codex/memories` pack root and takes its project.
    private static func derivedRepository(_ note: URL) -> URL? {
        var directory = note.deletingLastPathComponent()
        while directory.path != "/" {
            if let repository = MemoryCoversStamper.repositoryRoot(forPackRoot: directory) {
                return repository
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}
