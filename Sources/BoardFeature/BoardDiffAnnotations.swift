import CoreDomain
import Foundation

/// One user note on a displayed diff line (AC-O1): file, line and text. Never file contents.
public struct BoardDiffAnnotation: Equatable, Hashable, Codable, Sendable {
    public var path: String
    /// Line in the file after the change; nil for a removed line or a header line.
    public var line: Int?
    /// The hunk header the line sits in, e.g. `@@ -3,4 +3,6 @@`; nil outside a hunk.
    public var hunk: String?
    public var text: String

    public init(path: String, line: Int?, hunk: String?, text: String) {
        self.path = path
        self.line = line
        self.hunk = hunk
        self.text = text
    }

    /// `Datei:Zeile`, or `Datei (Hunk …)` / `Datei` when the line has no number in the new file.
    public var location: String {
        if let line {
            return "\(path):\(line)"
        }
        if let hunk {
            return "\(path) (\(hunk))"
        }
        return path
    }
}

/// Maps a line of a displayed unified diff to the file line it stands for.
public enum BoardDiffLocator {
    /// `index` counts the lines of `diff` from 0. Added and context lines yield their new-file line,
    /// removed and header lines yield nil; the hunk header is returned whenever the line is inside one.
    public static func locate(diff: String, index: Int) -> (line: Int?, hunk: String?) {
        var newLine = 0
        var hunk: String?
        for (number, raw) in diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let text = String(raw)
            if text.hasPrefix("@@") {
                hunk = header(of: text)
                newLine = newStart(of: text) ?? 0
                if number == index {
                    return (nil, hunk)
                }
                continue
            }
            guard hunk != nil else {
                if number == index {
                    return (nil, nil)
                }
                continue
            }
            if text.hasPrefix("-") || text.hasPrefix("\\") {
                if number == index {
                    return (nil, hunk)
                }
            } else {
                if number == index {
                    return (newLine, hunk)
                }
                newLine += 1
            }
        }
        return (nil, hunk)
    }

    /// `@@ -a,b +c,d @@` without the trailing function context.
    private static func header(of line: String) -> String {
        let afterOpen = line.index(line.startIndex, offsetBy: 2)
        guard let close = line.range(of: "@@", range: afterOpen ..< line.endIndex) else { return line }
        return String(line[line.startIndex ..< close.upperBound])
    }

    private static func newStart(of header: String) -> Int? {
        guard let plus = header.firstIndex(of: "+") else { return nil }
        let digits = header[header.index(after: plus)...].prefix { $0.isNumber }
        return Int(digits)
    }
}

/// Text and idempotency key of the issue comment "## Anmerkungen zum Diff".
public enum BoardDiffAnnotationComment {
    public static let heading = "## Anmerkungen zum Diff"
    static let markerPrefix = "<!-- tc-diff-annotations:"

    /// Same issue and same notes give the same key, so a repeated send is recognised.
    public static func key(for reference: BoardIssueReference, annotations: [BoardDiffAnnotation]) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        var material = reference.text
        for note in annotations {
            material += "\n\(note.path)\u{1F}\(note.line.map(String.init) ?? "")\u{1F}\(note.text)"
        }
        for byte in material.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }

    /// The single handback text for the bound session: the notes first, then the free comment.
    public static func handback(note: String, annotations: [BoardDiffAnnotation]) -> String {
        let free = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !annotations.isEmpty else { return free }
        var parts = ["Anmerkungen zum Diff (\(annotations.count)):"]
        parts += annotations.map { "- \($0.location): \($0.text)" }
        if !free.isEmpty {
            parts += ["", free]
        }
        return parts.joined(separator: "\n")
    }

    /// Paths, lines and the user's words only (a pasted token or password masked like intake text, AC-14);
    /// the key rides along as a hidden marker.
    public static func text(annotations: [BoardDiffAnnotation], key: String) -> String {
        let lines = annotations.map { note in
            let words = BoardSecretMasking.mask(note.text.trimmingCharacters(in: .whitespacesAndNewlines)).text
                .replacingOccurrences(of: "\n", with: "\n  ")
            return "- `\(note.location)`: \(words)"
        }
        return ([heading, ""] + lines + ["", "\(markerPrefix)\(key) -->"]).joined(separator: "\n")
    }
}

/// Keys of annotation comments already posted. The adapter port cannot list comments, so the cockpit
/// remembers its own sends; a comment posted by another cockpit install is not recognised (ceiling).
public protocol BoardAnnotationLedger: Sendable {
    func contains(_ key: String) async -> Bool
    func record(_ key: String) async
}

public actor InMemoryBoardAnnotationLedger: BoardAnnotationLedger {
    private var keys = Set<String>()
    public init() {}
    public func contains(_ key: String) -> Bool {
        keys.contains(key)
    }

    public func record(_ key: String) {
        keys.insert(key)
    }
}

public extension BoardWorkflow {
    /// The issue bound to a session, if any: the delegation's binding is the only link.
    static func issue(forSession sessionID: String, in items: [BoardItem]) -> BoardIssueReference? {
        items.first { $0.binding?.sessionID.lowercased() == sessionID.lowercased() }?.reference
    }

    /// Comments the notes once. Returns false when the ledger already holds the key (nothing is sent);
    /// a failed comment is not recorded, so a later send tries again.
    @discardableResult
    func commentDiffAnnotations(
        on reference: BoardIssueReference, annotations: [BoardDiffAnnotation], ledger: any BoardAnnotationLedger,
    ) async throws -> Bool {
        guard !annotations.isEmpty else { return false }
        let key = BoardDiffAnnotationComment.key(for: reference, annotations: annotations)
        if await ledger.contains(key) {
            return false
        }
        try await board.comment(
            on: reference,
            text: BoardDiffAnnotationComment.text(annotations: annotations, key: key),
        )
        await ledger.record(key)
        return true
    }
}
