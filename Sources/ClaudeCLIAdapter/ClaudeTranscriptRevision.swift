import CryptoKit
import Foundation

/// Exact source bytes for a handoff preview; reading never opens or resumes a CLI.
public enum ClaudeTranscriptRevision {
    /// A conversation that was never created stays absent; that state is its revision.
    public static func readOrAbsent(sessionID: UUID, directory: URL, configuration: URL?) throws -> String {
        let file = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: directory, configurationDirectory: configuration,
        )
        guard FileManager.default.fileExists(atPath: file.path) else { return "absent" }
        return try read(sessionID: sessionID, directory: directory, configuration: configuration)
    }

    public static func read(sessionID: UUID, directory: URL, configuration: URL?) throws -> String {
        let file = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: directory, configurationDirectory: configuration,
        )
        return try SHA256.hash(data: Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }
}
