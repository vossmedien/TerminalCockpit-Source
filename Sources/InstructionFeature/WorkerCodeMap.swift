import Foundation

/// Exported types per top-level source folder (Swift `public`/`open` types, JS/TS `export`s),
/// found by a plain text scan (no model, no index).
/// Ceiling: a regex over declaration lines misses multi-line or macro-generated declarations; a
/// language server or the repository's own symbol index would be the upgrade path.
public enum WorkerCodeMap {
    public static let byteCap = 2048
    static let symbolsPerFolder = 12
    static let sourceRoots = ["Sources", "src", "lib", "packages", "app"]
    static let extensions: Set = ["swift", "ts", "tsx", "js", "mjs", "jsx"]
    static let skippedFolders: Set = ["node_modules", "build", "dist", "DerivedData", "Pods", "vendor"]
    static let header = "Code-Karte (öffentliche Symbole je Ordner, automatisch, unvollständig):"
    private static let maxFileBytes = 200_000

    /// The declaration patterns; compiled once per map.
    struct Patterns {
        let swift = try? NSRegularExpression(
            pattern: #"^[ \t]*(?:@\w+(?:\([^)\n]*\))?\s+)*(?:public|open)\s+(?:(?:final|static|indirect|"#
                + #"nonisolated)\s+)*(?:struct|enum|class|protocol|actor|typealias)\s+([A-Za-z_]\w*)"#,
            options: .anchorsMatchLines,
        )
        let script = try? NSRegularExpression(
            pattern: #"^[ \t]*export\s+(?:default\s+)?(?:declare\s+)?(?:async\s+)?(?:abstract\s+)?"#
                + #"(?:function\*?|class|interface|type|enum|const)\s+([A-Za-z_$][\w$]*)"#,
            options: .anchorsMatchLines,
        )
    }

    /// Folders holding one of `preferring` (the worker's required sources) come first.
    public static func build(
        root: URL, preferring: [String] = [], budget: Duration = .milliseconds(400), cap: Int = byteCap,
    ) -> String? {
        let deadline = ContinuousClock.now + budget
        let patterns = Patterns()
        var folders: [(String, [String])] = []
        let all = topLevelFolders(root)
        let preferred = all.filter { folder in
            let path = relativePath(folder, root: root)
            return preferring.contains { $0 == path || $0.hasPrefix(path + "/") }
        }
        for folder in preferred + all.filter({ !preferred.contains($0) }) {
            guard ContinuousClock.now < deadline else { break }
            let symbols = scan(folder, patterns: patterns, deadline: deadline)
            if !symbols.isEmpty {
                folders.append((relativePath(folder, root: root), symbols))
            }
        }
        return render(folders, cap: cap)
    }

    /// Lines in folder order; a line that would exceed the cap is left out, the rest still fit.
    static func render(_ folders: [(String, [String])], cap: Int = byteCap) -> String? {
        var text = header
        var added = 0
        for (folder, symbols) in folders {
            let shown = symbols.prefix(symbolsPerFolder).joined(separator: ", ")
            let line = "\n" + folder + ": " + shown + (symbols.count > symbolsPerFolder ? ", …" : "")
            guard text.utf8.count + line.utf8.count <= cap else { continue }
            text += line
            added += 1
        }
        return added == 0 ? nil : text
    }

    static func symbols(in text: String, fileExtension: String, patterns: Patterns = Patterns()) -> [String] {
        guard let expression = fileExtension == "swift" ? patterns.swift : patterns.script else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private static func topLevelFolders(_ root: URL) -> [URL] {
        let manager = FileManager.default
        return sourceRoots.flatMap { name -> [URL] in
            let base = root.appending(path: name, directoryHint: .isDirectory)
            guard let children = try? manager.contentsOfDirectory(
                at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles],
            ) else { return [] }
            let folders = children.filter(isDirectory).filter { !skippedFolders.contains($0.lastPathComponent) }
            return folders.isEmpty ? [base] : folders.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    /// Stops a folder once it has more than one line's worth; the time budget bounds the whole walk.
    private static func scan(_ folder: URL, patterns: Patterns, deadline: ContinuousClock.Instant) -> [String] {
        guard let files = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
        ) else { return [] }
        var found: [String] = []
        var seen = Set<String>()
        while found.count <= symbolsPerFolder, ContinuousClock.now < deadline,
              let file = files.nextObject() as? URL {
            if skippedFolders.contains(file.lastPathComponent), isDirectory(file) {
                files.skipDescendants()
                continue
            }
            guard extensions.contains(file.pathExtension),
                  ((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) <= maxFileBytes,
                  let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for symbol in symbols(in: text, fileExtension: file.pathExtension, patterns: patterns)
                where seen.insert(symbol).inserted {
                found.append(symbol)
            }
        }
        return found
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private static func relativePath(_ folder: URL, root: URL) -> String {
        let rootPath = root.resolvingSymlinksInPath().path
        let path = folder.resolvingSymlinksInPath().path
        return path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : path
    }
}
