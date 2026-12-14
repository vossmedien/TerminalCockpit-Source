import CodexRuntime
import CryptoKit
import Darwin
import Foundation

struct BenchmarkArtifactIdentity: Equatable, Sendable {
    let canonicalURL: URL
    let executableIdentity: CodexExecutableIdentity
    let contentSHA256: String

    static func captureCurrent() throws -> Self {
        guard let argument = CommandLine.arguments.first else {
            throw BenchmarkEnvironmentError.invalidOutput
        }
        return try capture(URL(filePath: argument))
    }

    static func capture(_ requestedURL: URL) throws -> Self {
        let canonical = requestedURL.standardizedFileURL.resolvingSymlinksInPath()
        guard requestedURL.isFileURL,
              canonical.path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: canonical.path)
        else {
            throw BenchmarkEnvironmentError.invalidArtifact
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: canonical.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              permissions & 0o022 == 0
        else {
            throw BenchmarkEnvironmentError.invalidArtifact
        }
        return try Self(
            canonicalURL: canonical,
            executableIdentity: CodexExecutableIdentity.capture(canonical),
            contentSHA256: fileSHA256(canonical),
        )
    }

    var evidence: BenchmarkArtifactEvidence {
        BenchmarkArtifactEvidence(
            canonicalPathSHA256: Self.sha256(Data(canonicalURL.path.utf8)),
            contentSHA256: contentSHA256,
            identity: .init(identity: executableIdentity),
        )
    }
}

private extension BenchmarkArtifactIdentity {
    static func fileSHA256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
