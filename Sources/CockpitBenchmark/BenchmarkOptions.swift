import CodexRuntime
import Foundation

struct BenchmarkOptions: Equatable, Sendable {
    static let requiredSessionCounts = [1, 4, 8, 12]

    let codexURL: URL
    let expectedCodexVersion: String
    let benchmarkSHA256: String
    let profileRoot: URL
    let workingDirectory: URL
    let sourceRoot: URL
    let expectedSourceRevision: String
    let sessionCounts: [Int]
    let readinessProbe: Bool
    let sampleCount: Int
    let inputIterations: Int
    let idleSettleSeconds: Int
    let idleCPUTimeWindowMilliseconds: Int
    let launchStaggerMilliseconds: Int
    let readyTimeoutSeconds: Int
    let outputURL: URL

    static func parse(arguments: [String] = CommandLine.arguments) throws -> Self {
        let values = try argumentValues(arguments)
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let readinessProbe = try readinessProbe(values["--readiness-probe"])
        let counts = try parseCounts(values["--counts"] ?? "1,4,8,12", readinessProbe: readinessProbe)
        let version = try codexVersion(required(values, option: "--expected-codex-version"))
        let artifactSHA = try sha256(required(values, option: "--benchmark-sha256"))
        let revision = try sourceRevision(required(values, option: "--source-revision"))

        return try makeOptions(
            values: values,
            currentDirectory: cwd,
            counts: counts,
            readinessProbe: readinessProbe,
            version: version,
            artifactSHA: artifactSHA,
            revision: revision,
        )
    }
}

private extension BenchmarkOptions {
    static func makeOptions(
        values: [String: String],
        currentDirectory: URL,
        counts: [Int],
        readinessProbe: Bool,
        version: String,
        artifactSHA: String,
        revision: String,
    ) throws -> Self {
        try Self(
            codexURL: absoluteURL(required(values, option: "--codex")),
            expectedCodexVersion: version,
            benchmarkSHA256: artifactSHA,
            profileRoot: absoluteURL(required(values, option: "--profile"), directory: true),
            workingDirectory: absoluteURL(values["--cwd"] ?? currentDirectory.path, directory: true),
            sourceRoot: absoluteURL(values["--source-root"] ?? currentDirectory.path, directory: true),
            expectedSourceRevision: revision,
            sessionCounts: counts,
            readinessProbe: readinessProbe,
            sampleCount: boundedInt(values["--samples"] ?? "5", option: "--samples", range: 1 ... 20),
            inputIterations: boundedInt(
                values["--input-iterations"] ?? "20",
                option: "--input-iterations",
                range: 1 ... 100,
            ),
            idleSettleSeconds: boundedInt(
                values["--idle-settle-seconds"] ?? "15",
                option: "--idle-settle-seconds",
                range: 1 ... 300,
            ),
            idleCPUTimeWindowMilliseconds: boundedInt(
                values["--idle-cpu-window-ms"] ?? "1000",
                option: "--idle-cpu-window-ms",
                range: 100 ... 10000,
            ),
            launchStaggerMilliseconds: boundedInt(
                values["--launch-stagger-ms"] ?? "250",
                option: "--launch-stagger-ms",
                range: 0 ... 10000,
            ),
            readyTimeoutSeconds: boundedInt(
                values["--ready-timeout-seconds"] ?? "45",
                option: "--ready-timeout-seconds",
                range: 1 ... 300,
            ),
            outputURL: absoluteURL(required(values, option: "--output")),
        )
    }

    static let supportedOptions: Set<String> = [
        "--codex", "--expected-codex-version", "--benchmark-sha256",
        "--profile", "--cwd", "--source-root",
        "--source-revision", "--counts", "--samples", "--input-iterations",
        "--idle-settle-seconds", "--idle-cpu-window-ms", "--launch-stagger-ms",
        "--ready-timeout-seconds", "--readiness-probe", "--output",
    ]

    static func argumentValues(_ arguments: [String]) throws -> [String: String] {
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let option = arguments[index]
            guard supportedOptions.contains(option) else { throw BenchmarkOptionError.unknownOption(option) }
            guard values[option] == nil else { throw BenchmarkOptionError.duplicateOption(option) }
            guard index + 1 < arguments.count else { throw BenchmarkOptionError.missingValue(option) }
            values[option] = arguments[index + 1]
            index += 2
        }
        return values
    }

    static func required(_ values: [String: String], option: String) throws -> String {
        guard let value = values[option], !value.isEmpty else { throw BenchmarkOptionError.missingValue(option) }
        return value
    }

    static func parseCounts(_ value: String, readinessProbe: Bool) throws -> [Int] {
        let rawValues = value.split(separator: ",", omittingEmptySubsequences: false)
        let values = rawValues.compactMap { Int($0) }
        guard values.count == rawValues.count,
              readinessProbe ? values == [1] : values == requiredSessionCounts
        else {
            throw BenchmarkOptionError.invalidValue("--counts")
        }
        return values
    }

    static func readinessProbe(_ value: String?) throws -> Bool {
        guard let value else { return false }
        guard value == "true" else { throw BenchmarkOptionError.invalidValue("--readiness-probe") }
        return true
    }

    static func sourceRevision(_ value: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard (40 ... 64).contains(value.count), value.unicodeScalars.allSatisfy(allowed.contains) else {
            throw BenchmarkOptionError.invalidValue("--source-revision")
        }
        return value.lowercased()
    }

    static func sha256(_ value: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard value.count == 64, value.unicodeScalars.allSatisfy(allowed.contains) else {
            throw BenchmarkOptionError.invalidValue("--benchmark-sha256")
        }
        return value.lowercased()
    }

    static func codexVersion(_ value: String) throws -> String {
        let pattern = #"^codex-cli [0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$"#
        guard value.utf8.count <= 128,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              value.range(of: pattern, options: .regularExpression) != nil
        else {
            throw BenchmarkOptionError.invalidValue("--expected-codex-version")
        }
        return value
    }

    static func absoluteURL(_ value: String, directory: Bool = false) throws -> URL {
        guard CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(value) else {
            throw BenchmarkOptionError.invalidValue("path")
        }
        return URL(filePath: value, directoryHint: directory ? .isDirectory : .notDirectory)
    }

    static func boundedInt(_ value: String, option: String, range: ClosedRange<Int>) throws -> Int {
        guard let result = Int(value), range.contains(result) else {
            throw BenchmarkOptionError.invalidValue(option)
        }
        return result
    }
}

enum BenchmarkOptionError: LocalizedError, Equatable {
    case duplicateOption(String)
    case invalidValue(String)
    case missingValue(String)
    case unknownOption(String)

    var errorDescription: String? {
        switch self {
        case let .duplicateOption(option): "Option wurde mehrfach angegeben: \(option)."
        case let .invalidValue(option): "Ungültiger Wert für \(option)."
        case let .missingValue(option): "Fehlender Wert für \(option)."
        case let .unknownOption(option): "Unbekannte Option: \(option)."
        }
    }
}
