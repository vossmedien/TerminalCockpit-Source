import ClaudeCLIAdapter
import CoreDomain
import Foundation

extension ClaudeActivityMonitor {
    struct ReplySource: Equatable {
        let transcriptID: UUID
        let directory: URL
        let configurationDirectory: URL?

        init(_ target: Target) {
            transcriptID = target.transcriptID
            directory = target.directory.standardizedFileURL
            configurationDirectory = target.configurationDirectory?.standardizedFileURL
        }
    }

    func retainReplySources(_ targets: [Target]) {
        let selected = Dictionary(
            targets.map { ($0.sessionID, ReplySource($0)) },
            uniquingKeysWith: { first, _ in first },
        )
        recentReplies = recentReplies.filter { selected[$0.key] == replySources[$0.key] }
        replySources = selected
    }

    /// A short/failed tail read while a file is being appended must not erase a known reply.
    /// The publisher combines this retained read with its own bounded, source-bound history.
    func retainReplies(_ reads: [(Target, ClaudeTranscript)]) {
        for (target, transcript) in reads where replySources[target.sessionID] == ReplySource(target) {
            let replies = Array(transcript.messages.filter { $0.role == .assistant }.suffix(12))
            if !replies.isEmpty {
                recentReplies[target.sessionID] = replies
            }
        }
    }
}
