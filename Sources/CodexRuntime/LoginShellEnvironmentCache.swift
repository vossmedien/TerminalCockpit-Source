import Foundation

public struct LoginShellEnvironmentSnapshot: Equatable, Sendable {
    public let values: [String: String]
    public let shellURL: URL
    public let capturedAt: Date

    public init(values: [String: String], shellURL: URL, capturedAt: Date) {
        self.values = values
        self.shellURL = shellURL
        self.capturedAt = capturedAt
    }
}

public actor LoginShellEnvironmentCache {
    private let executor: any CodexProcessExecuting
    private let sourceEnvironment: [String: String]
    private let maximumAge: TimeInterval
    private var cachedSnapshot: LoginShellEnvironmentSnapshot?

    public init(
        executor: any CodexProcessExecuting = CodexProcessExecutor(),
        sourceEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        maximumAge: TimeInterval = 1800,
    ) {
        self.executor = executor
        self.sourceEnvironment = sourceEnvironment
        self.maximumAge = maximumAge
    }

    public func snapshot(forceRefresh: Bool = false) async throws -> LoginShellEnvironmentSnapshot {
        if !forceRefresh,
           let cachedSnapshot,
           Date().timeIntervalSince(cachedSnapshot.capturedAt) < maximumAge {
            return cachedSnapshot
        }

        let shellURL = resolvedShellURL()
        let output = try await executor.run(
            executable: shellURL,
            arguments: ["-lc", Self.captureCommand],
            environment: sourceEnvironment,
            timeout: .seconds(30),
        )
        guard output.status == 0 else {
            throw LoginShellEnvironmentError.shellExited(output.status)
        }
        let values = try Self.parse(output.stdout)
        let snapshot = LoginShellEnvironmentSnapshot(values: values, shellURL: shellURL, capturedAt: Date())
        cachedSnapshot = snapshot
        return snapshot
    }

    public func invalidate() {
        cachedSnapshot = nil
    }
}

public enum LoginShellEnvironmentError: Error, Equatable, LocalizedError, Sendable {
    case malformedOutput
    case shellExited(Int32)

    public var errorDescription: String? {
        switch self {
        case .malformedOutput: String(
                localized: "Die Login-Shell hat keine gültige Environment-Sektion geliefert.",
                bundle: .main,
            )
        case let .shellExited(status): String(
                localized: "Die Login-Shell wurde mit Status \(status) beendet.",
                bundle: .main,
            )
        }
    }
}

extension LoginShellEnvironmentCache {
    static func parse(_ data: Data) throws -> [String: String] {
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.upperBound ..< data.endIndex)
        else { throw LoginShellEnvironmentError.malformedOutput }

        let payload = data[startRange.upperBound ..< endRange.lowerBound]
        let entries = payload.split(separator: 0, omittingEmptySubsequences: true)
        guard entries.count <= 4096 else { throw LoginShellEnvironmentError.malformedOutput }
        var environment: [String: String] = [:]
        for entry in entries {
            guard let separator = entry.firstIndex(of: 61), separator != entry.startIndex else { continue }
            let keyData = entry[..<separator]
            let valueData = entry[entry.index(after: separator)...]
            guard let key = String(data: keyData, encoding: .utf8),
                  let value = String(data: valueData, encoding: .utf8)
            else { throw LoginShellEnvironmentError.malformedOutput }
            environment[key] = value
        }
        guard !environment.isEmpty else { throw LoginShellEnvironmentError.malformedOutput }
        return environment
    }
}

private extension LoginShellEnvironmentCache {
    func resolvedShellURL() -> URL {
        if let shell = sourceEnvironment["SHELL"], shell.hasPrefix("/"),
           FileManager.default.isExecutableFile(atPath: shell) {
            return URL(filePath: shell)
        }
        return URL(filePath: "/bin/zsh")
    }

    static let markerName = "__TERMINAL_COCKPIT_ENV_6B3B51E7__"
    static let startMarker = Data([0]) + Data("\(markerName)_START".utf8) + Data([0])
    static let endMarker = Data("\(markerName)_END".utf8) + Data([0])
    static let captureCommand = """
    /usr/bin/printf '\\0\(markerName)_START\\0'; /usr/bin/env -0; \
    /usr/bin/printf '\(markerName)_END\\0'
    """
}
