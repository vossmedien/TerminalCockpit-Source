import Foundation

/// Whether the code a note covers still matches what the note was stamped against. Present only on
/// notes that declare `covers`; every other note serializes exactly as before.
public struct MemoryStaleness: Codable, Equatable, Sendable {
    /// True when the note may be outdated: covered code changed, was added or removed, could not be
    /// read, or the note was never stamped. An agent verifies such a note against the code.
    public let stale: Bool
    /// Machine-readable cause: `current`, `changed`, `unstamped` or `no-repository`.
    public let reason: String
    /// Covered paths whose content differs from the stamp, plus paths that now match but were not stamped.
    public let changedPaths: [String]
    /// Stamped paths that no longer exist.
    public let missingPaths: [String]
    /// Covered paths that exist but could not be read or exceed the size cap.
    public let unreadablePaths: [String]
    /// Paths beyond the per-list cap or beyond the scan ceiling, so a short list is never mistaken for
    /// a complete one.
    public let omittedPaths: Int

    public init(
        stale: Bool,
        reason: String,
        changedPaths: [String] = [],
        missingPaths: [String] = [],
        unreadablePaths: [String] = [],
        omittedPaths: Int = 0,
    ) {
        self.stale = stale
        self.reason = reason
        self.changedPaths = changedPaths
        self.missingPaths = missingPaths
        self.unreadablePaths = unreadablePaths
        self.omittedPaths = omittedPaths
    }
}

/// The `covers` declaration of a note: path specs relative to the project repository, plus the
/// `covers-stamp` entries (`path hash16`) written by an explicit stamp action.
struct MemoryCoversDeclaration: Equatable {
    var specs: [String] = []
    var stamp: [String: String] = [:]

    /// Reads the YAML-subset frontmatter (`covers:` / `covers-stamp:` lists of `- item`). Nil when the
    /// note has no frontmatter or declares no covers.
    static func parse(_ content: String) -> MemoryCoversDeclaration? {
        guard let block = frontmatter(in: content) else { return nil }
        var declaration = MemoryCoversDeclaration()
        var key = ""
        for line in block.lines {
            let text = String(line)
            if text.hasPrefix("- ") || text.hasPrefix("  - ") {
                let item = text.drop(while: { $0 == " " }).dropFirst(2).trimmingCharacters(in: .whitespaces)
                guard !item.isEmpty else { continue }
                if key == "covers" {
                    declaration.specs.append(item)
                } else if key == "covers-stamp", let split = item.lastIndex(of: " ") {
                    declaration.stamp[String(item[..<split])] = String(item[item.index(after: split)...])
                }
            } else if text.hasSuffix(":"), !text.hasPrefix(" ") {
                key = String(text.dropLast())
            } else {
                key = ""
            }
        }
        return declaration.specs.isEmpty ? nil : declaration
    }

    /// Lines strictly between the opening and closing `---`, with the index of the closing line.
    static func frontmatter(in content: String) -> (lines: [Substring], closingIndex: Int)? {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let close = lines.indices.dropFirst().first(where: {
                  lines[$0].trimmingCharacters(in: .whitespaces) == "---"
              })
        else { return nil }
        return (Array(lines[1 ..< close]), close)
    }
}
