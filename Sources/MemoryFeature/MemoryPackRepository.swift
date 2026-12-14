import Foundation

public struct MemoryPackRepository: Sendable {
    public static let allowedExtensions = Set(["md", "jsonl", "txt"])

    private let root: URL
    /// Project repository that `covers` paths resolve against; nil for packs without one (global).
    let coversRoot: URL?

    public init(root: URL, coversRoot: URL? = nil) throws {
        let standardized = root.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath()
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard standardized.path == resolved.path,
              fileManager.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              fileManager.isReadableFile(atPath: resolved.path)
        else { throw MemoryPackRepositoryError.invalidRoot }
        self.root = resolved
        self.coversRoot = coversRoot
    }

    public func summary(maxBytes: Int = 12000) throws -> String? {
        try boundedText(
            relativePath: "memory_summary.md",
            maxBytes: maxBytes,
            missingIsNil: true,
            allowsTruncation: true,
        )
    }

    public func registry(maxBytes: Int = 32000) throws -> MemoryReadExcerpt {
        let url = try validatedURL(relativePath: "MEMORY.md")
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let content = try boundedText(
            relativePath: "MEMORY.md",
            maxBytes: maxBytes,
            allowsTruncation: true,
        ) ?? ""
        let lineCount = content.isEmpty ? 0 : content.split(separator: "\n", omittingEmptySubsequences: false).count
        let truncated = fileSize > maxBytes
        // Ceiling: an oversized registry is cut at `maxBytes` instead of being read whole. Its real line
        // count stays unknown, so `totalLines` is only the counted prefix and the cut is reported. Source
        // coordinates exclude the appended cut marker and the line the byte limit split, so
        // `nextStartLine` resumes at the first line that was not delivered whole.
        let completeLines = truncated ? max(0, lineCount - 2) : lineCount
        return MemoryReadExcerpt(
            path: "MEMORY.md",
            startLine: 1,
            endLine: completeLines,
            totalLines: completeLines,
            truncated: truncated,
            content: content,
        )
    }

    public func read(
        relativePath: String,
        startLine: Int = 1,
        maxLines: Int = 120,
    ) throws -> MemoryReadExcerpt {
        let safeStart = max(1, startLine)
        let safeLineCount = min(max(1, maxLines), 200)
        let content = try boundedText(relativePath: relativePath, maxBytes: 1_048_576) ?? ""
        let lines: [Substring] = content.isEmpty
            ? []
            : content.split(separator: "\n", omittingEmptySubsequences: false)
        guard safeStart <= lines.count else {
            return MemoryReadExcerpt(
                path: relativePath, startLine: safeStart, endLine: lines.count,
                totalLines: lines.count, content: "", staleness: staleness(of: content),
            )
        }
        let startIndex = safeStart - 1
        let endIndex = min(lines.count, startIndex + safeLineCount)
        return MemoryReadExcerpt(
            path: relativePath,
            startLine: safeStart,
            endLine: max(safeStart, endIndex),
            totalLines: lines.count,
            content: lines[startIndex ..< endIndex].joined(separator: "\n"),
            staleness: staleness(of: content),
        )
    }

    /// `offset` continues the order of a previous page; matches are sorted before the page is cut, so a
    /// later page never inserts matches in front of hits that were already delivered.
    public func search(query: String, maxResults: Int = 12, offset: Int = 0) throws -> MemorySearchOutcome {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else {
            return MemorySearchOutcome(matches: [], totalMatches: 0, inspectedFiles: 0)
        }
        let resultLimit = min(max(1, maxResults), 24)
        var collected: [MemorySearchMatch] = []
        var totalMatches = 0
        var inspectedFiles = 0
        var budgetExhausted = false
        try scanMatches(
            query: normalizedQuery,
            collected: &collected,
            totalMatches: &totalMatches,
            inspectedFiles: &inspectedFiles,
            budgetExhausted: &budgetExhausted,
        )
        let sorted = collected.sorted { ($0.path, $0.line) < ($1.path, $1.line) }
        let pageStart = min(max(0, offset), sorted.count)
        let pageEnd = min(sorted.count, pageStart + resultLimit)
        return MemorySearchOutcome(
            matches: withStaleness(Array(sorted[pageStart ..< pageEnd])),
            totalMatches: totalMatches,
            inspectedFiles: inspectedFiles,
            budgetExhausted: budgetExhausted,
        )
    }
}

private extension MemoryPackRepository {
    /// Attaches staleness to hits of notes that declare `covers`; one check per distinct note on the page.
    func withStaleness(_ matches: [MemorySearchMatch]) -> [MemorySearchMatch] {
        var byPath: [String: MemoryStaleness?] = [:]
        return matches.map { match in
            if byPath[match.path] == nil {
                let content = try? boundedText(relativePath: match.path, maxBytes: 1_048_576)
                byPath[match.path] = .some(content.flatMap { staleness(of: $0) })
            }
            guard let staleness = byPath[match.path] ?? nil else { return match }
            return MemorySearchMatch(path: match.path, line: match.line, excerpt: match.excerpt, staleness: staleness)
        }
    }

    /// Ceiling: the scan walks the root inside its file, byte and collection budget instead of stopping
    /// at `max_results`, because only a full count makes `totalMatches` honest. The budget bounds the
    /// extra work; a cut sets `budgetExhausted` instead of silently presenting a partial count.
    func scanMatches(
        query: String,
        collected: inout [MemorySearchMatch],
        totalMatches: inout Int,
        inspectedFiles: inout Int,
        budgetExhausted: inout Bool,
    ) throws {
        var inspectedBytes = 0
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
        ) else {
            budgetExhausted = true
            return
        }
        for case let fileURL as URL in enumerator {
            guard inspectedFiles < SearchBudget.files, inspectedBytes < SearchBudget.bytes else {
                budgetExhausted = true
                return
            }
            guard let file = try inspectedFile(at: fileURL) else { continue }
            inspectedFiles += 1
            inspectedBytes += file.size
            let content = try boundedText(relativePath: file.relativePath, maxBytes: 1_048_576) ?? ""
            appendMatches(
                in: content,
                relativePath: file.relativePath,
                query: query,
                total: &totalMatches,
                to: &collected,
            )
        }
        budgetExhausted = totalMatches > collected.count
    }

    func inspectedFile(at fileURL: URL) throws -> (relativePath: String, size: Int)? {
        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              Self.allowedExtensions.contains(fileURL.pathExtension.lowercased())
        else { return nil }
        let size = values.fileSize ?? 0
        guard size <= 1_048_576 else { return nil }
        let relativePath = try validatedRelativePath(for: fileURL)
        return (relativePath, size)
    }

    func appendMatches(
        in content: String,
        relativePath: String,
        query: String,
        total: inout Int,
        to results: inout [MemorySearchMatch],
    ) {
        for (index, line) in content.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard line.localizedCaseInsensitiveContains(query) else { continue }
            total += 1
            guard results.count < SearchBudget.collectedMatches else { continue }
            results.append(MemorySearchMatch(
                path: relativePath,
                line: index + 1,
                excerpt: String(line.prefix(360)),
            ))
        }
    }
}

private extension MemoryPackRepository {
    func boundedText(
        relativePath: String,
        maxBytes: Int,
        missingIsNil: Bool = false,
        allowsTruncation: Bool = false,
    ) throws -> String? {
        let url = try validatedURL(relativePath: relativePath)
        let fileManager = FileManager.default
        guard fileManager.isReadableFile(atPath: url.path) else {
            if missingIsNil {
                return nil
            }
            throw MemoryPackRepositoryError.fileUnavailable
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        let wasTruncated = data.count > maxBytes
        guard !wasTruncated || allowsTruncation else { throw MemoryPackRepositoryError.fileTooLarge }
        let boundedData = wasTruncated ? data.prefix(maxBytes) : data[...]
        let decoded: String
        if let exact = String(data: boundedData, encoding: .utf8) {
            decoded = exact
        } else if wasTruncated {
            var repaired = Data(boundedData)
            while !repaired.isEmpty, String(data: repaired, encoding: .utf8) == nil {
                repaired.removeLast()
            }
            guard let repairedText = String(data: repaired, encoding: .utf8) else {
                throw MemoryPackRepositoryError.fileUnavailable
            }
            decoded = repairedText
        } else {
            throw MemoryPackRepositoryError.fileUnavailable
        }
        var text = decoded
        if wasTruncated {
            text += String(localized: "\n[Memory-Datei am sicheren Leselimit gekürzt]", bundle: .main)
        }
        guard !text.isEmpty || data.isEmpty else {
            throw MemoryPackRepositoryError.fileUnavailable
        }
        return text
    }

    func validatedURL(relativePath: String) throws -> URL {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard !relativePath.hasPrefix("/"),
              !components.isEmpty,
              !components.contains(".."),
              !components.contains("."),
              !components.contains(where: { $0.hasPrefix(".") }),
              Self.allowedExtensions.contains((relativePath as NSString).pathExtension.lowercased())
        else { throw MemoryPackRepositoryError.invalidPath }
        let relative = components.joined(separator: "/")
        let candidate = root.appending(path: relative).standardizedFileURL
        let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath()
        let resolved = parent.appending(path: candidate.lastPathComponent).standardizedFileURL
        guard isInsideRoot(resolved),
              !containsSymlink(from: resolved)
        else { throw MemoryPackRepositoryError.invalidPath }
        return resolved
    }

    func validatedRelativePath(for fileURL: URL) throws -> String {
        let resolved = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        guard isInsideRoot(resolved) else { throw MemoryPackRepositoryError.invalidPath }
        let rootComponents = root.pathComponents.count
        return resolved.pathComponents.dropFirst(rootComponents).joined(separator: "/")
    }

    func isInsideRoot(_ url: URL) -> Bool {
        url.path == root.path || url.path.hasPrefix(root.path + "/")
    }

    func containsSymlink(from url: URL) -> Bool {
        let rootComponents = root.pathComponents.count
        var current = root
        for component in url.pathComponents.dropFirst(rootComponents) {
            current.append(path: component)
            guard let values = try? current.resourceValues(forKeys: [.isSymbolicLinkKey]) else { continue }
            if values.isSymbolicLink == true {
                return true
            }
        }
        return false
    }
}

private enum SearchBudget {
    static let files = 2000
    static let bytes = 16_777_216
    /// Hard ceiling for collected matches; paging past it is impossible, which `budgetExhausted` reports.
    static let collectedMatches = 4096
}
