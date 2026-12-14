import CodexRuntime
import Foundation

struct LoginProbeOptions: Sendable {
    let codexURL: URL
    let profileRoot: URL
    let outputURL: URL
    let expectedCLIVersion: String
    let timeout: Duration

    static func parse(arguments: [String] = CommandLine.arguments) throws -> Self {
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            guard index + 1 < arguments.count else { throw LoginProbeError.missingValue(arguments[index]) }
            let flag = arguments[index]
            guard Self.allowedFlags.contains(flag) else { throw LoginProbeError.unknownFlag(flag) }
            guard values[flag] == nil else { throw LoginProbeError.duplicateFlag(flag) }
            values[flag] = arguments[index + 1]
            index += 2
        }

        let codex = try required("--codex", values: values)
        let profile = try required("--profile", values: values)
        let output = try required("--output", values: values)
        let expectedVersion = try required("--expected-cli-version", values: values)
        guard let seconds = Int(values["--timeout"] ?? "600"), 30 ... 1800 ~= seconds else {
            throw LoginProbeError.invalidTimeout
        }
        let codexURL = try canonicalExistingURL(codex, flag: "--codex")
        let profileURL = try canonicalExistingURL(profile, flag: "--profile", directory: true)
        let outputURL = try privateOutputURL(output)
        guard !pathsOverlap(profileURL, outputURL.deletingLastPathComponent()),
              !contains(profileURL, codexURL)
        else {
            throw LoginProbeError.unsafePathOverlap
        }
        return Self(
            codexURL: codexURL,
            profileRoot: profileURL,
            outputURL: outputURL,
            expectedCLIVersion: expectedVersion,
            timeout: .seconds(seconds),
        )
    }

    private static let allowedFlags: Set<String> = [
        "--codex", "--profile", "--output", "--expected-cli-version", "--timeout",
    ]

    private static func required(_ flag: String, values: [String: String]) throws -> String {
        guard let value = values[flag], !value.isEmpty else { throw LoginProbeError.missingValue(flag) }
        return value
    }

    private static func canonicalExistingURL(
        _ value: String,
        flag: String,
        directory: Bool = false,
    ) throws -> URL {
        let url = URL(filePath: value, directoryHint: directory ? .isDirectory : .notDirectory)
        var isDirectory = ObjCBool(false)
        guard CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(value),
              CodexRuntimePaths.canonicalExistingURL(url)?.path == value,
              FileManager.default.fileExists(atPath: value, isDirectory: &isDirectory),
              isDirectory.boolValue == directory
        else {
            throw LoginProbeError.nonAbsolutePath(flag)
        }
        return url
    }

    private static func privateOutputURL(_ value: String) throws -> URL {
        let url = URL(filePath: value, directoryHint: .notDirectory)
        let parent = url.deletingLastPathComponent()
        guard CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(value),
              CodexRuntimePaths.canonicalExistingURL(parent)?.path == parent.path
        else {
            throw LoginProbeError.nonAbsolutePath("--output")
        }
        return url
    }

    private static func pathsOverlap(_ first: URL, _ second: URL) -> Bool {
        contains(first, second) || contains(second, first)
    }

    private static func contains(_ directory: URL, _ candidate: URL) -> Bool {
        let directoryComponents = directory.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        guard directoryComponents.count <= candidateComponents.count else { return false }
        return zip(directoryComponents, candidateComponents).allSatisfy { $0.0 == $0.1 }
    }
}

enum LoginProbeError: Equatable, LocalizedError, Sendable {
    case appServerUnavailable
    case capabilityContractUnavailable
    case duplicateFlag(String)
    case evidenceValidationFailed
    case invalidTimeout
    case invalidLoginChallenge
    case loginCompletionMismatch
    case loginFailed
    case missingValue(String)
    case missingExecutableIdentity
    case nonAbsolutePath(String)
    case profileIdentityChanged
    case profileNotFresh
    case preauthenticatedProfile
    case preexistingCredentials
    case processNotReaped
    case timedOut
    case accountMissing
    case accountTypeMissing
    case unsafePathOverlap
    case unexpectedCLIVersion(expected: String, actual: String)
    case unknownFlag(String)

    var errorDescription: String? {
        switch self {
        case .appServerUnavailable: "Die geprüfte Codex CLI bietet keinen App-Server an."
        case .capabilityContractUnavailable: "Der stabile Login-Vertrag der Codex CLI ist nicht verfügbar."
        case let .duplicateFlag(flag): "Doppeltes Argument: \(flag)."
        case .evidenceValidationFailed: "Der Login-Nachweis erfüllt nicht alle Sicherheitsbedingungen."
        case .invalidTimeout: "Der Login-Timeout muss zwischen 30 und 1800 Sekunden liegen."
        case .invalidLoginChallenge: "Die Codex CLI lieferte keinen sicheren Device-Code-Login."
        case .loginCompletionMismatch: "Die Login-Bestätigung gehört nicht zum gestarteten Device-Code-Login."
        case .loginFailed: "Der Device-Code-Login wurde nicht erfolgreich abgeschlossen."
        case let .missingValue(flag): "Fehlender Wert für \(flag)."
        case let .nonAbsolutePath(flag): "\(flag) muss ein absoluter Pfad sein."
        case .profileIdentityChanged: "Die Identität des privaten Profilordners hat sich geändert."
        case .profileNotFresh: "Der Profilordner muss für den Nachweislauf leer sein."
        case .preauthenticatedProfile: "Das Nachweisprofil war bereits angemeldet."
        case .preexistingCredentials: "Das Nachweisprofil enthielt bereits Zugangsdaten."
        case .processNotReaped: "Der Login-App-Server wurde nicht vollständig beendet."
        case .missingExecutableIdentity: "Die Identität der offiziellen Codex CLI fehlt."
        case .timedOut: "Der Device-Code-Login wurde nicht rechtzeitig abgeschlossen."
        case .accountMissing: "Login meldete Erfolg, aber account/read lieferte keinen Account."
        case .accountTypeMissing: "Der angemeldete Account hat keinen auswertbaren Typ."
        case .unsafePathOverlap: "CLI, Profil und Reportziel müssen sicher getrennt liegen."
        case let .unexpectedCLIVersion(expected, actual):
            "Unerwartete Codex-Version: erwartet \(expected), erhalten \(actual)."
        case let .unknownFlag(flag): "Unbekanntes Argument: \(flag)."
        }
    }
}
