import Foundation

/// Owned files feed the worker's commit allowlist; an entry that names no path (a prose label like
/// „Frontend-Komponenten“) matches nothing there, so the diff gate refuses every commit.
public extension DelegationContract {
    /// A path the refusal shows as an example of a valid entry.
    static let ownedFilesPathExample = "frontend/src/features/"

    /// Whether `entry` names a path: a `/` separator, a file extension (a dot followed by a name part
    /// that ends the entry, e.g. `Package.swift`, `.swiftlint.yml`, so prose like „z.B. Header“ is no
    /// file), a glob character (`*`, `?`, `[`) or a `device:` resource.
    static func isPathLikeOwnedFile(_ entry: String) -> Bool {
        let text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if deviceResourceName(text) != nil || text.contains(where: { "/*?[".contains($0) }) {
            return true
        }
        return text.range(of: #"\.[\p{L}\p{N}_-]+$"#, options: .regularExpression) != nil
    }

    /// The entries of `entries` that name no path, in their order.
    static func invalidOwnedFiles(_ entries: [String]) -> [String] {
        entries.filter { !isPathLikeOwnedFile($0) }
    }

    /// This contract's owned-file entries that name no path; empty when all are paths.
    var invalidOwnedFiles: [String] {
        Self.invalidOwnedFiles(ownedFiles)
    }

    /// Why a delegation with these prose entries is refused, with a valid example.
    static func ownedFilesRefusal(_ invalid: [String]) -> String {
        let named = invalid.map { "„\($0)“" }.joined(separator: ", ")
        return "owned_files enthält keinen Pfad: \(named). Nenne Dateien oder Ordner relativ zum Repository "
            + "mit „/“, Dateiendung oder Glob, z. B. `\(ownedFilesPathExample)`, `Package.swift` "
            + "oder `Sources/*.swift`."
    }
}
