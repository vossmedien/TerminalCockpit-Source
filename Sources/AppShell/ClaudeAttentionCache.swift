import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// The transcript part of `ClaudeAttention` per session, judged once per transcript revision. Its
/// reply-marker and decision heuristics scan the last replies with regexes; they ran on the main
/// thread for every Claude tile on every pass (sample of build 1603: ~12 % of the main thread).
/// The activity pass now calls this off the main thread, and an unchanged transcript is not judged
/// again. Holds one entry per session read in the last pass (`retain`), so it stays bounded.
final class ClaudeAttentionCache: @unchecked Sendable {
    /// What the parsed transcript is read from; an unchanged file reads the same (`ReadCache`).
    struct Key: Equatable {
        let transcriptID: UUID
        let directory: URL
        let configurationDirectory: URL?
        let revision: String
        let modifiedAt: Date
        let isTailTruncated: Bool
        let messageCount: Int
    }

    static let shared = ClaudeAttentionCache()

    private let lock = NSLock()
    private var entries: [SessionID: (key: Key, attention: ClaudeAttention)] = [:]
    private var judged = 0

    /// How often a transcript was judged rather than served from the cache, for tests.
    var evaluations: Int {
        lock.withLock { judged }
    }

    /// The session's attention for this read, with its current background work applied.
    func attention(
        for target: ClaudeActivityMonitor.Target, transcript: ClaudeTranscript, work: SessionBackgroundWork?,
    ) -> ClaudeAttention {
        var attention = base(for: target, transcript: transcript)
        attention.apply(work)
        return attention
    }

    /// Drops the sessions this pass did not read: a closed tile or a rebound conversation.
    func retain(_ sessionIDs: Set<SessionID>) {
        lock.withLock {
            entries = entries.filter { sessionIDs.contains($0.key) }
        }
    }

    private func base(for target: ClaudeActivityMonitor.Target, transcript: ClaudeTranscript) -> ClaudeAttention {
        // Without a modification date an unchanged size does not prove unchanged content.
        guard let modifiedAt = transcript.modifiedAt else {
            lock.withLock { judged += 1 }
            return ClaudeAttention(transcript: transcript)
        }
        let key = Key(
            transcriptID: target.transcriptID, directory: target.directory,
            configurationDirectory: target.configurationDirectory, revision: transcript.revision,
            modifiedAt: modifiedAt, isTailTruncated: transcript.isTailTruncated,
            messageCount: transcript.messages.count,
        )
        if let hit = lock.withLock({ entries[target.sessionID] }), hit.key == key {
            return hit.attention
        }
        let attention = ClaudeAttention(transcript: transcript)
        lock.withLock {
            judged += 1
            entries[target.sessionID] = (key, attention)
        }
        return attention
    }
}
