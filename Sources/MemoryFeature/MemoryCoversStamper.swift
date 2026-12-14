import Foundation

/// The explicit write side of note staleness: records the current content hashes of the covered files in
/// the note's `covers-stamp` frontmatter block. The memory server never calls this at runtime; it runs
/// only through the `memory-stamp` helper command.
public enum MemoryCoversStamper {
    public enum StampError: LocalizedError, Equatable {
        case noCovers
        case unresolvable([String])
        case truncated
        case unreadableNote

        public var errorDescription: String? {
            switch self {
            case .noCovers: "Die Notiz deklariert kein covers im Frontmatter."
            case let .unresolvable(paths): "Nicht lesbare oder fehlende covers-Pfade: " + paths.joined(separator: ", ")
            case .truncated: "covers überschreitet die Grenze von \(MemoryCoversResolver.maxFiles) Dateien."
            case .unreadableNote: "Die Notiz ist nicht als UTF-8 lesbar oder nicht beschreibbar."
            }
        }
    }

    /// Pack root `<repo>/.codex/memories` -> `<repo>`; nil for any other layout (e.g. the global pack).
    public static func repositoryRoot(forPackRoot root: URL) -> URL? {
        let components = root.standardizedFileURL.pathComponents
        guard components.count > 3, components.suffix(2) == [".codex", "memories"] else { return nil }
        return root.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Returns the number of stamped files. Refuses to stamp when a covered path is missing or unreadable,
    /// so a stamp always describes the code the note was actually checked against.
    @discardableResult
    public static func stamp(note: URL, repository: URL) throws -> Int {
        guard let content = try? String(contentsOf: note, encoding: .utf8) else { throw StampError.unreadableNote }
        guard let declaration = MemoryCoversDeclaration.parse(content),
              let block = MemoryCoversDeclaration.frontmatter(in: content)
        else { throw StampError.noCovers }
        let resolution = MemoryCoversResolver(base: repository).resolve(specs: declaration.specs)
        guard resolution.unreadable.isEmpty else { throw StampError.unresolvable(resolution.unreadable.sorted()) }
        guard !resolution.hashes.isEmpty else { throw StampError.unresolvable(declaration.specs) }
        guard !resolution.truncated else { throw StampError.truncated }

        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let closing = block.closingIndex
        var kept: [String] = []
        var skipping = false
        for line in lines[1 ..< closing] {
            if line == "covers-stamp:" {
                skipping = true
            } else if skipping, line.hasPrefix(" ") || line.hasPrefix("- ") {
                continue
            } else {
                skipping = false
                kept.append(line)
            }
        }
        kept.append("covers-stamp:")
        kept += resolution.hashes.sorted { $0.key < $1.key }.map { "  - \($0.key) \($0.value)" }
        lines.replaceSubrange(1 ..< closing, with: kept)
        do {
            try lines.joined(separator: "\n").write(to: note, atomically: true, encoding: .utf8)
        } catch {
            throw StampError.unreadableNote
        }
        return resolution.hashes.count
    }
}
