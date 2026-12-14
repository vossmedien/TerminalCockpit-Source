import CryptoKit
import Foundation

/// The existing native-Goal task owns one escalation episode, including across GUI restarts.
/// Read timestamps and foreground turns do not create another blocked episode.
public struct OrchestrationGoalStall: Codable, Equatable, Sendable {
    public let id: UUID
    public let sourceIdentity: String
    public let since: Date
    public var notifiedLeads: Set<String> = []
    public var coordinatorAsked = false
    public var userNotified = false
    /// Set when a restart loop opened the episode (TC#144) rather than a blocked native Goal; absent in
    /// episodes stored before.
    public var restartsWithoutProgress: Int?

    public init(sourceIdentity: String, since: Date, restartsWithoutProgress: Int? = nil) {
        id = UUID()
        self.sourceIdentity = sourceIdentity
        self.since = since
        self.restartsWithoutProgress = restartsWithoutProgress
    }

    /// The episode of a restart loop on an active goal: opened once when the loop is due, kept while it
    /// loops, gone once progress ends it. A paused or finished goal makes no output by design.
    public static func restartLoop(
        previous: Self?, watch: OrchestrationRestartWatch?, goalActive: Bool, identity: String, since now: Date,
    ) -> Self? {
        guard goalActive, let watch, watch.isLooping else { return nil }
        if previous?.restartsWithoutProgress != nil {
            return previous
        }
        guard watch.escalationDue else { return nil }
        return .init(sourceIdentity: identity, since: now, restartsWithoutProgress: watch.restartsWithoutProgress)
    }
}

/// What counts as progress between two process starts: a new agent output, a new tool result or a new
/// commit. A mark nobody could read is no evidence either way.
public struct OrchestrationRestartProgress: Codable, Equatable, Sendable {
    public var output: String?
    public var toolResult: String?
    public var commit: String?

    public init(output: String? = nil, toolResult: String? = nil, commit: String? = nil) {
        self.output = output
        self.toolResult = toolResult
        self.commit = commit
    }

    /// The newest agent output and tool result of a session read, as digests. Only the agent's own lines
    /// (`Codex: `) and tool evidence (`Tool `) count: user turns, in either runtime's wording and including the
    /// Cockpit's continuation after a restart, are no progress.
    public init(messages: [String], commit: String? = nil) {
        func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        }
        self.init(
            output: messages.last { $0.hasPrefix("Codex: ") }.map(digest),
            toolResult: messages.last { $0.hasPrefix("Tool ") }.map(digest), commit: commit,
        )
    }
}

/// Counts the process starts of one bound worker goal without progress in between (TC#144). Past
/// `threshold` the existing stall path escalates once; progress resets the count and ends the loop.
public struct OrchestrationRestartWatch: Codable, Equatable, Sendable {
    public static let threshold = 3
    /// The task (native Goal) the count belongs to: another goal starts from zero.
    public let source: String
    public private(set) var process: Int32?
    public private(set) var baseline = OrchestrationRestartProgress()
    public private(set) var progressedSinceStart = false
    public private(set) var restartsWithoutProgress = 0
    public private(set) var escalated = false

    public init(source: String) {
        self.source = source
    }

    /// More restarts without progress than the threshold allows.
    public var isLooping: Bool {
        restartsWithoutProgress > Self.threshold
    }

    /// The loop crossed the threshold and has not been escalated yet.
    public var escalationDue: Bool {
        isLooping && !escalated
    }

    /// One observation of the running process and what it shows. Progress is compared first, so a commit or
    /// output seen together with the new process still counts for the run before it. A restart while the goal
    /// owes no work (`counting` false: paused, complete, at a limit) is no restart without progress.
    @discardableResult
    public mutating func observe(
        process: Int32, progress: OrchestrationRestartProgress, counting: Bool = true,
    ) -> Bool {
        merge(progress)
        defer { self.process = process }
        guard let previous = self.process, previous != process else { return false }
        if counting, !progressedSinceStart {
            restartsWithoutProgress += 1
        }
        progressedSinceStart = false
        return true
    }

    /// The stored watches by tile key, as one value: unreadable data reads as none.
    public static func decoded(_ data: Data?) -> [String: Self] {
        data.flatMap { try? JSONDecoder().decode([String: Self].self, from: $0) } ?? [:]
    }

    /// The stored watches with `watch` under `key`, keeping only the keys still present.
    public static func encoded(
        _ watch: Self, for key: String, into data: Data?, keeping present: Set<String>,
    ) -> Data? {
        var stored = decoded(data).filter { present.contains($0.key) }
        stored[key] = watch
        return try? JSONEncoder().encode(stored)
    }

    /// Recorded once the stall path holds the escalation; it stays until progress resets the count.
    public mutating func markEscalated() {
        escalated = true
    }

    private mutating func merge(_ next: OrchestrationRestartProgress) {
        let marks: [WritableKeyPath<OrchestrationRestartProgress, String?>] = [\.output, \.toolResult, \.commit]
        for mark in marks {
            guard let value = next[keyPath: mark] else { continue }
            if let known = baseline[keyPath: mark], known != value {
                progressedSinceStart = true
                restartsWithoutProgress = 0
                escalated = false
            }
            baseline[keyPath: mark] = value
        }
    }
}
