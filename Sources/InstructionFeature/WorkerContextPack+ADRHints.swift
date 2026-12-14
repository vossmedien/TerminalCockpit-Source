import Foundation

public extension WorkerContextPack {
    /// The context pack plus the ADRs whose text names a module or file the worker touches.
    static func buildWithADRHints(
        contextFiles: [String], ownedFiles: [String], directory: String,
    ) async -> String? {
        let pack = await build(contextFiles: contextFiles, ownedFiles: ownedFiles, directory: directory)
        let paths = requiredSources(contextFiles: contextFiles, ownedFiles: ownedFiles)
        let hints = await Task.detached(priority: .utility) {
            WorkerADRHints.build(root: URL(fileURLWithPath: directory, isDirectory: true), paths: paths)
        }.value
        let parts = [pack, hints].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}

/// Up to three ADRs (title and path) whose text names a module (`Sources/<Module>/…`,
/// `Tests/<Module>Tests/…`) or a file stem of the worker's sources. Deterministic: most names
/// matched first, then the ADR's file name; a line beyond the byte cap is left out.
/// Ceiling: plain word matching over the ADR text; a module named only in prose ("Claude-Adapter")
/// is missed. An ADR index with explicit module tags would be the upgrade path.
public enum WorkerADRHints {
    public static let byteCap = 600
    static let maxHints = 3
    static let folder = "docs/adr"
    static let header = "ADR-Hinweise (nennen ein betroffenes Modul, vor Architekturänderungen lesen):"
    private static let maxFileBytes = 100_000
    /// Shorter file stems ("View", "Model") would match nearly every ADR.
    private static let minimumStemLength = 8

    public struct Hint: Equatable, Sendable {
        public let path: String
        public let title: String
        public let matches: Int
    }

    public static func build(root: URL, paths: [String], cap: Int = byteCap) -> String? {
        let terms = terms(for: paths)
        guard !terms.isEmpty else { return nil }
        let base = root.appending(path: folder, directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.fileSizeKey]))
            ?? []
        let adrs = files.filter { $0.pathExtension == "md" && $0.lastPathComponent.first?.isNumber == true }
            .compactMap { url -> (path: String, text: String)? in
                guard ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) <= maxFileBytes,
                      let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return (folder + "/" + url.lastPathComponent, text)
            }
        return render(rank(adrs, terms: terms), cap: cap)
    }

    /// Module names and long file stems of the worker's paths; globs contribute their module only.
    static func terms(for paths: [String]) -> Set<String> {
        var terms = Set<String>()
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count >= 2, parts[0] == "Sources" || parts[0] == "Tests", !parts[1].contains("*") {
                let module = parts[0] == "Tests" && parts[1]
                    .hasSuffix("Tests") ? String(parts[1].dropLast(5)) : parts[1]
                if !module.isEmpty {
                    terms.insert(module)
                }
            }
            if let last = parts.last, !last.contains("*") {
                let stem = (last as NSString).deletingPathExtension
                if stem.count >= minimumStemLength, stem != parts.dropLast().last {
                    terms.insert(stem)
                }
            }
        }
        return terms
    }

    static func rank(_ adrs: [(path: String, text: String)], terms: Set<String>) -> [Hint] {
        adrs.compactMap { adr -> Hint? in
            let matches = terms.count(where: { mentions(adr.text, $0) })
            guard matches > 0 else { return nil }
            return Hint(path: adr.path, title: title(of: adr.text, fallback: adr.path), matches: matches)
        }
        .sorted { $0.matches != $1.matches ? $0.matches > $1.matches : $0.path < $1.path }
    }

    static func render(_ hints: [Hint], cap: Int = byteCap) -> String? {
        var text = header
        var added = 0
        for hint in hints where added < maxHints {
            let line = "\n- " + hint.title + ": " + hint.path
            guard text.utf8.count + line.utf8.count <= cap else { continue }
            text += line
            added += 1
        }
        return added == 0 ? nil : text
    }

    /// The name as a whole word: "AppShell" does not match "AppShellTests".
    static func mentions(_ text: String, _ term: String) -> Bool {
        var searchRange = text.startIndex ..< text.endIndex
        while let found = text.range(of: term, range: searchRange) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            if !isWordCharacter(before), !isWordCharacter(after) {
                return true
            }
            searchRange = found.upperBound ..< text.endIndex
        }
        return false
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber || character == "_"
    }

    private static func title(of text: String, fallback: String) -> String {
        let first = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let title = first.hasPrefix("#") ? first.drop { $0 == "#" || $0 == " " } : ""
        return title.isEmpty ? fallback : String(title.prefix(120))
    }
}
