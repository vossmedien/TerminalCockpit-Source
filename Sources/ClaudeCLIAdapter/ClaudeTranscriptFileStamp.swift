import Foundation

public extension ClaudeTranscript {
    static func currentRevision(sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?) -> String? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        return ClaudeFileStatus(url).map { "\($0.size)" }
    }

    /// Size and modification date of the transcript file, from one `stat`: a cache keyed by it
    /// notices a same-size rewrite, which the size-only `revision` does not.
    static func fileStamp(sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?) -> String? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        return ClaudeFileStatus(url).map { "\($0.size)|\($0.modifiedAt.timeIntervalSince1970)|\($0.inode)" }
    }
}
