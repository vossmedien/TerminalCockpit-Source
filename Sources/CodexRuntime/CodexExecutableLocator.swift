import Foundation

public struct CodexExecutableResolution: Equatable, Sendable {
    public enum Source: String, Sendable {
        case explicit
        case nativeHomebrew
        case userLocal
        case path
        case intelHomebrewFallback
    }

    public let url: URL
    public let source: Source

    public init(url: URL, source: Source) {
        self.url = url
        self.source = source
    }
}

public struct CodexExecutableLocator: Sendable {
    public init() {}

    public func locate(
        environment: [String: String],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
    ) throws -> CodexExecutableResolution {
        if let explicitPath = environment["CODEX_BINARY"], !explicitPath.isEmpty {
            let url = URL(filePath: explicitPath)
            guard isExecutable(url, fileManager: fileManager) else {
                throw CodexExecutableError.invalidExplicitPath(explicitPath)
            }
            return CodexExecutableResolution(url: canonical(url), source: .explicit)
        }

        for candidate in candidates(environment: environment, homeDirectory: homeDirectory)
            where isExecutable(candidate.url, fileManager: fileManager) {
            return CodexExecutableResolution(url: canonical(candidate.url), source: candidate.source)
        }
        throw CodexExecutableError.notFound
    }
}

public enum CodexExecutableError: Error, Equatable, LocalizedError, Sendable {
    case invalidExplicitPath(String)
    case notFound

    public var errorDescription: String? {
        switch self {
        case let .invalidExplicitPath(path): String(
                localized: "CODEX_BINARY ist nicht ausführbar: \(path)",
                bundle: .main,
            )
        case .notFound: String(localized: "Die native Codex CLI wurde nicht gefunden.", bundle: .main)
        }
    }
}

private extension CodexExecutableLocator {
    typealias Candidate = (url: URL, source: CodexExecutableResolution.Source)

    func candidates(environment: [String: String], homeDirectory: URL) -> [Candidate] {
        var candidates: [Candidate] = [
            (URL(filePath: "/opt/homebrew/bin/codex"), .nativeHomebrew),
            (homeDirectory.appending(path: ".local/bin/codex"), .userLocal),
        ]
        let pathCandidates = environment["PATH", default: ""]
            .split(separator: ":")
            .map { URL(filePath: String($0)).appending(path: "codex") }
            .map { ($0, CodexExecutableResolution.Source.path) }
        candidates += pathCandidates
        candidates.append((URL(filePath: "/usr/local/bin/codex"), .intelHomebrewFallback))

        var seen: Set<String> = []
        return candidates.filter { seen.insert(canonical($0.url).path).inserted }
    }

    func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    func isExecutable(_ url: URL, fileManager: FileManager) -> Bool {
        url.path.hasPrefix("/") && fileManager.isExecutableFile(atPath: url.path)
    }
}
