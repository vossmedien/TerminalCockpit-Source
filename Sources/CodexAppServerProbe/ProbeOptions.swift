import CodexRuntime
import Foundation

struct ProbeOptions: Sendable {
    private static let supportedFlags = Set([
        "--codex",
        "--cwd",
        "--expected-cli-version",
        "--output",
        "--profiles",
    ])

    let codexURL: URL
    let profilesRoot: URL
    let workingDirectory: URL
    let outputURL: URL
    let expectedCLIVersion: String

    static func parse(arguments: [String] = CommandLine.arguments) throws -> Self {
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let flag = arguments[index]
            guard supportedFlags.contains(flag) else { throw ProbeOptionsError.unknownOption }
            guard values[flag] == nil else { throw ProbeOptionsError.duplicateOption }
            guard index + 1 < arguments.count else { throw ProbeOptionsError.missingValue }
            let value = arguments[index + 1]
            guard !value.isEmpty, !value.hasPrefix("--") else { throw ProbeOptionsError.missingValue }
            values[flag] = value
            index += 2
        }

        let codexURL = try requiredAbsoluteURL("--codex", values: values, expectedDirectory: false)
        let profilesRoot = try requiredAbsoluteURL("--profiles", values: values, expectedDirectory: true)
        let workingDirectory = try requiredAbsoluteURL("--cwd", values: values, expectedDirectory: true)
        let outputURL = try requiredOutputURL(values: values)
        try requireNonOverlapping([
            codexURL,
            profilesRoot,
            workingDirectory,
            outputURL.deletingLastPathComponent(),
        ])
        return try Self(
            codexURL: codexURL,
            profilesRoot: profilesRoot,
            workingDirectory: workingDirectory,
            outputURL: outputURL,
            expectedCLIVersion: requiredExpectedCLIVersion(values),
        )
    }

    private static func requiredAbsoluteURL(
        _ flag: String,
        values: [String: String],
        expectedDirectory: Bool,
    ) throws -> URL {
        guard let value = values[flag] else { throw ProbeOptionsError.missingRequiredOption }
        let url = URL(filePath: value, directoryHint: expectedDirectory ? .isDirectory : .notDirectory)
        var isDirectory = ObjCBool(false)
        guard CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(value),
              CodexRuntimePaths.canonicalExistingURL(url)?.path == value,
              FileManager.default.fileExists(atPath: value, isDirectory: &isDirectory),
              isDirectory.boolValue == expectedDirectory
        else {
            throw ProbeOptionsError.invalidAbsolutePath
        }
        return url
    }

    private static func requiredOutputURL(values: [String: String]) throws -> URL {
        guard let value = values["--output"] else { throw ProbeOptionsError.missingRequiredOption }
        let url = URL(filePath: value, directoryHint: .notDirectory)
        let parent = url.deletingLastPathComponent()
        guard CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(value),
              CodexRuntimePaths.canonicalExistingURL(parent)?.path == parent.path
        else {
            throw ProbeOptionsError.invalidAbsolutePath
        }
        return url
    }

    private static func requiredExpectedCLIVersion(_ values: [String: String]) throws -> String {
        guard let value = values["--expected-cli-version"] else {
            throw ProbeOptionsError.missingExpectedCLIVersion
        }
        guard value.trimmingCharacters(in: .whitespacesAndNewlines) == value,
              !value.contains("\0"),
              !value.isEmpty
        else {
            throw ProbeOptionsError.invalidExpectedCLIVersion
        }
        return value
    }

    private static func requireNonOverlapping(_ urls: [URL]) throws {
        for firstIndex in urls.indices {
            for secondIndex in urls.indices where secondIndex > firstIndex {
                let first = urls[firstIndex].pathComponents
                let second = urls[secondIndex].pathComponents
                if first.starts(with: second) || second.starts(with: first) {
                    throw ProbeOptionsError.unsafePathOverlap
                }
            }
        }
    }
}

enum ProbeOptionsError: String, Error, Equatable, LocalizedError {
    case duplicateOption = "duplicate_option"
    case invalidAbsolutePath = "invalid_absolute_path"
    case invalidExpectedCLIVersion = "invalid_expected_cli_version"
    case missingExpectedCLIVersion = "missing_expected_cli_version"
    case missingRequiredOption = "missing_required_option"
    case missingValue = "missing_value"
    case unsafePathOverlap = "unsafe_path_overlap"
    case unknownOption = "unknown_option"

    var errorDescription: String? {
        rawValue
    }
}
