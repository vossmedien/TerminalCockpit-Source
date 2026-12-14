import Foundation
import VoiceInputFeature

enum ProjectVoiceLexiconBuilder {
    static func terms(for context: VoiceInputRecognitionContext) async -> [String] {
        await Task.detached(priority: .utility) {
            collectTerms(for: context)
        }.value
    }

    private static func collectTerms(for context: VoiceInputRecognitionContext) -> [String] {
        var collector = OrderedVoiceTerms(limit: 160)
        context.customTerms.forEach { collector.append($0) }
        context.projectName.map { collector.append($0) }

        let rootPath = context.projectRootPath ?? context.workingDirectoryPath
        guard let rootPath else { return collector.values }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        collector.append(root.lastPathComponent)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
        ) else {
            return collector.values
        }

        var visitedItems = 0
        var inspectedSources = 0
        while let url = enumerator.nextObject() as? URL,
              visitedItems < 1500,
              !collector.isFull {
            visitedItems += 1
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
            if values?.isDirectory == true, excludedDirectoryNames.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            collector.append(url.lastPathComponent)
            collector.append(url.deletingPathExtension().lastPathComponent)
            guard values?.isRegularFile == true,
                  inspectedSources < 48,
                  sourceExtensions.contains(url.pathExtension.localizedLowercase),
                  (values?.fileSize ?? Int.max) <= 160_000,
                  let source = try? String(contentsOf: url, encoding: .utf8)
            else {
                continue
            }
            inspectedSources += 1
            declaredSymbols(in: source).forEach { collector.append($0) }
        }
        return collector.values
    }

    private static func declaredSymbols(in source: String) -> [String] {
        let declarationKinds = "actor|class|enum|func|interface|protocol|record|struct|typealias|trait"
        let pattern = #"\b(?:\#(declarationKinds))\s+([A-Za-z_][A-Za-z0-9_]*)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(source.startIndex..., in: source)
        return expression.matches(in: source, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let symbolRange = Range(match.range(at: 1), in: source)
            else { return nil }
            return String(source[symbolRange])
        }
    }

    private static let excludedDirectoryNames: Set<String> = [
        ".build", ".git", "DerivedData", "Pods", "build", "dist", "node_modules", "vendor",
    ]

    private static let sourceExtensions: Set<String> = [
        "c", "cc", "cpp", "go", "h", "hpp", "java", "js", "jsx", "kt", "m", "mm",
        "php", "py", "rs", "swift", "ts", "tsx",
    ]
}

private struct OrderedVoiceTerms {
    let limit: Int
    private(set) var values: [String] = []
    private var normalized: Set<String> = []

    init(limit: Int) {
        self.limit = limit
    }

    var isFull: Bool {
        values.count >= limit
    }

    mutating func append(_ candidate: String) {
        guard !isFull else { return }
        let term = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.count >= 2, term.count <= 96,
              term.rangeOfCharacter(from: .letters) != nil,
              !term.hasPrefix("."),
              !ignoredTerms.contains(term.localizedLowercase),
              normalized.insert(term.localizedLowercase).inserted
        else {
            return
        }
        values.append(term)
    }

    private let ignoredTerms: Set<String> = [
        "build", "config", "docs", "index", "main", "package", "readme", "resources", "sources", "tests",
    ]
}
