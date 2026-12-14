import Foundation

public enum CodexExecutableTrustRequirement: Equatable, Sendable {
    case officialOpenAIAppleSilicon
    case testFixture
}

public enum CodexExecutableTrustError: LocalizedError, Equatable, Sendable {
    case nonCanonicalPath
    case unsafeFile
    case unsupportedArchitecture
    case invalidSignature
    case unexpectedSigner

    public var errorDescription: String? {
        switch self {
        case .nonCanonicalPath:
            String(localized: "Der Codex-Pfad ist nicht kanonisch.", bundle: .main)
        case .unsafeFile:
            String(
                localized: "Die Codex-Datei ist kein privates, unveränderbares reguläres Benutzerfile.",
                bundle: .main,
            )
        case .unsupportedArchitecture:
            String(localized: "Die Codex-Datei enthält keine native arm64-Architektur.", bundle: .main)
        case .invalidSignature:
            String(localized: "Die Codex-Signatur ist ungültig.", bundle: .main)
        case .unexpectedSigner:
            String(localized: "Die Codex-Datei wurde nicht vom erwarteten OpenAI-Team signiert.", bundle: .main)
        }
    }
}

struct CodexExecutableTrustVerifier: Sendable {
    private static let openAITeamIdentifier = "2DC432GLL2"

    let executor: any CodexProcessExecuting
    let signatureVerifier: any CodexCodeSignatureVerifying

    init(
        executor: any CodexProcessExecuting,
        signatureVerifier: any CodexCodeSignatureVerifying = SystemCodexCodeSignatureVerifier(),
    ) {
        self.executor = executor
        self.signatureVerifier = signatureVerifier
    }

    func verify(_ executableURL: URL) async throws -> CodexExecutableIdentity {
        let canonical = executableURL.standardizedFileURL.resolvingSymlinksInPath()
        guard executableURL.isFileURL, canonical == executableURL.standardizedFileURL else {
            throw CodexExecutableTrustError.nonCanonicalPath
        }
        try verifyFileAttributes(canonical)
        let identity = try CodexExecutableIdentity.capture(canonical)
        try await verifyArchitecture(canonical)
        try verifySignature(canonical)
        try identity.validate(canonical)
        return identity
    }
}

private extension CodexExecutableTrustVerifier {
    func verifyFileAttributes(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              permissions & 0o022 == 0
        else {
            throw CodexExecutableTrustError.unsafeFile
        }
    }

    func verifyArchitecture(_ url: URL) async throws {
        let output = try await executor.run(
            executable: URL(fileURLWithPath: "/usr/bin/lipo"),
            arguments: ["-archs", url.path],
            environment: nil,
            timeout: .seconds(30),
        )
        let text = String(bytes: output.stdout + output.stderr, encoding: .utf8) ?? ""
        guard output.status == 0, text.split(whereSeparator: \.isWhitespace).contains("arm64") else {
            throw CodexExecutableTrustError.unsupportedArchitecture
        }
    }

    func verifySignature(_ url: URL) throws {
        let teamIdentifier: String
        do {
            teamIdentifier = try signatureVerifier.teamIdentifier(for: url)
        } catch CodexCodeSignatureInspectionError.missingTeamIdentifier {
            throw CodexExecutableTrustError.unexpectedSigner
        } catch {
            throw CodexExecutableTrustError.invalidSignature
        }
        guard teamIdentifier == Self.openAITeamIdentifier else {
            throw CodexExecutableTrustError.unexpectedSigner
        }
    }
}
