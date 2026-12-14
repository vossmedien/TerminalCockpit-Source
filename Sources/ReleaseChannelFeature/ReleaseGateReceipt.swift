import Foundation

/// The machine-made result of the project's quick gates (`gateCommand`) at one exact commit (TC#240).
/// It proves nothing for any other commit: a moved branch tip or a refreshed entry needs a new run.
public struct ReleaseGateReceipt: Codable, Equatable, Sendable {
    public enum Result: String, Codable, Sendable {
        case passed
        case failed
    }

    /// The only executor whose receipt counts: the Cockpit itself, never a worker's own claim.
    public static let cockpit = "cockpit"
    public static let failingLineLimit = 20
    public static let failingLineLength = 300

    /// The full commit SHA the gate ran at.
    public var commit: String
    public var result: Result
    public var command: String
    public var ranBy: String
    public var startedAt: Date
    public var finishedAt: Date
    /// At most `failingLineLimit` gate output lines, each cut to `failingLineLength` characters.
    public var failingLines: [String]
    public var logPath: String?

    public init(
        commit: String, result: Result, command: String, ranBy: String = ReleaseGateReceipt.cockpit,
        startedAt: Date, finishedAt: Date, failingLines: [String] = [], logPath: String? = nil,
    ) {
        self.commit = commit
        self.result = result
        self.command = command
        self.ranBy = ranBy
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.failingLines = Self.trimmed(failingLines)
        self.logPath = logPath
    }

    static func trimmed(_ lines: [String]) -> [String] {
        lines.prefix(failingLineLimit).map { $0.count > failingLineLength ? String($0.prefix(failingLineLength)) : $0 }
    }
}

/// Last non-conclusive gate attempt for one commit (TC#251): running, infrastructure wait (Exit 75), or crash/abort.
public struct ReleaseGateAttempt: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case running
        case infrastructure
        case aborted
    }

    public static let maximumRetries = 3
    public static let retryDelay: TimeInterval = 60

    public var commit: String
    public var outcome: Outcome
    public var exitStatus: Int32?
    public var reason: String
    public var startedAt: Date
    public var updatedAt: Date
    public var retryCount: Int
    public var nextRetryAt: Date?
    public var logPath: String?

    public init(
        commit: String, outcome: Outcome, exitStatus: Int32? = nil, reason: String,
        startedAt: Date, updatedAt: Date, retryCount: Int = 0, nextRetryAt: Date? = nil, logPath: String? = nil,
    ) {
        self.commit = commit
        self.outcome = outcome
        self.exitStatus = exitStatus
        self.reason = reason
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.retryCount = retryCount
        self.nextRetryAt = nextRetryAt
        self.logPath = logPath
    }

    public var retryExhausted: Bool {
        retryCount >= Self.maximumRetries
    }
}

/// What the status shows per queue entry: no gate configured, pending, green, red, infrastructure wait or aborted.
public enum ReleaseGateState: String, Codable, Equatable, Sendable {
    case notRequired
    case pending
    case passed
    case failed
    case infrastructure
    case aborted

    /// A receipt for another commit counts as no receipt: the entry is pending again (or names the latest attempt).
    public init(_ entry: ReleaseQueueEntry, required: Bool) {
        if let gate = entry.gate, gate.commit == entry.commit, gate.ranBy == ReleaseGateReceipt.cockpit {
            self = gate.result == .passed ? .passed : .failed
            return
        }
        guard required else {
            self = .notRequired
            return
        }
        if let attempt = entry.lastGateAttempt, attempt.commit == entry.commit {
            switch attempt.outcome {
            case .running: self = .pending
            case .infrastructure: self = .infrastructure
            case .aborted: self = .aborted
            }
            return
        }
        self = .pending
    }

    public var label: String {
        switch self {
        case .notRequired: "ohne Gate"
        case .pending: "Gate ausstehend"
        case .passed: "Gate grün"
        case .failed: "Gate rot"
        case .infrastructure: "Gate wartet (Infrastruktur)"
        case .aborted: "Gate abgebrochen"
        }
    }
}

/// One queued entry a candidate left out, with the reason the answer names (TC#240).
public struct ReleaseCandidateSkip: Codable, Equatable, Sendable {
    public var entryID: String
    public var branch: String
    public var commit: String
    public var reason: String

    public init(_ entry: ReleaseQueueEntry, state: ReleaseGateState) {
        entryID = entry.id
        branch = entry.branch
        commit = entry.commit
        let first = entry.gate?.failingLines.first.map { ": \($0)" } ?? ""
        switch state {
        case .failed:
            reason = "Gate rot für \(entry.commit.prefix(12))\(first)"
        case .infrastructure, .aborted:
            let detail = entry.lastGateAttempt.map { " (\($0.reason))" } ?? ""
            reason = "\(state.label) für \(entry.commit.prefix(12))\(detail)"
        default:
            reason = "kein grüner Gate-Beleg für \(entry.commit.prefix(12))"
        }
    }
}

/// The gate rules of the channel (TC#240), applied inside `ReleaseChannelStore.mutate` like `ReleaseChannel`.
public extension ReleaseChannel {
    /// Stores the Cockpit's gate result on a queued entry (TC#240). It counts only for exactly the entry's
    /// commit; an older run than the stored one for the same commit is ignored, so a later red beats an
    /// earlier green. Returns whether the receipt was stored.
    @discardableResult
    static func recordGate(
        _ state: inout ReleaseChannelState, entryID: String, receipt: ReleaseGateReceipt, now: Date,
    ) throws -> Bool {
        guard let index = state.queue.firstIndex(where: { $0.id == entryID || $0.branch == entryID }) else {
            throw ReleaseChannelError.entryMissing(entryID)
        }
        let entry = state.queue[index]
        guard entry.status == .queued else { throw ReleaseChannelError.entryInCandidate(entry.branch) }
        guard receipt.ranBy == ReleaseGateReceipt.cockpit else { throw ReleaseChannelError.invalid("ranBy") }
        guard receipt.commit == entry.commit else {
            throw ReleaseChannelError.gateCommitMismatch(entry.branch, entry.commit, receipt.commit)
        }
        if let stored = entry.gate, stored.commit == receipt.commit, stored.finishedAt > receipt.finishedAt {
            return false
        }
        state.queue[index].gate = ReleaseGateReceipt(
            commit: receipt.commit, result: receipt.result, command: receipt.command, ranBy: receipt.ranBy,
            startedAt: receipt.startedAt, finishedAt: receipt.finishedAt, failingLines: receipt.failingLines,
            logPath: receipt.logPath,
        )
        state.queue[index].lastGateAttempt = nil
        let detail = "\(entry.branch) @ \(entry.commit.prefix(12)): \(receipt.result.rawValue)"
        state.record("queue.gate", actor: ReleaseGateReceipt.cockpit, detail: detail, at: now)
        return true
    }

    /// Records a running, infrastructure-blocked (Exit 75) or aborted gate attempt so it stays visible (TC#251).
    static func recordGateAttempt(
        _ state: inout ReleaseChannelState, entryID: String, attempt: ReleaseGateAttempt, now: Date,
    ) throws {
        guard let index = state.queue.firstIndex(where: { $0.id == entryID || $0.branch == entryID }) else {
            throw ReleaseChannelError.entryMissing(entryID)
        }
        let entry = state.queue[index]
        guard entry.status == .queued else { throw ReleaseChannelError.entryInCandidate(entry.branch) }
        guard attempt.commit == entry.commit else {
            throw ReleaseChannelError.gateCommitMismatch(entry.branch, entry.commit, attempt.commit)
        }
        state.queue[index].lastGateAttempt = attempt
        if attempt.outcome != .running {
            let detail = "\(entry.branch) @ \(entry.commit.prefix(12)): \(attempt.outcome.rawValue) (\(attempt.reason))"
            state.record(
                "queue.gate.\(attempt.outcome.rawValue)",
                actor: ReleaseGateReceipt.cockpit,
                detail: detail,
                at: now,
            )
        }
    }

    /// Reconciles intentional ratchet baseline shrinks from `candidate` against `base` without allowing
    /// any count increase or newly added file exceptions (TC#251).
    static func reconcileBaseline(base: String, candidate: String) -> String {
        let candidateCounts = parseBaselineCounts(candidate)
        var out: [String] = []
        for raw in base.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                out.append(line); continue
            }
            guard let (count, file, suffix) = parseBaselineLine(trimmed) else { out.append(line); continue }
            let cand = candidateCounts[file] ?? 0
            if cand < count {
                if cand > 0 {
                    out.append("\(cand) \(file)\(suffix)")
                }
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private static func parseBaselineCounts(_ text: String) -> [String: Int] {
        var result: [String: Int] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#"), let (count, file, _) = parseBaselineLine(line) else { continue }
            result[file] = count
        }
        return result
    }

    private static func parseBaselineLine(_ line: String) -> (Int, String, String)? {
        let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard parts.count == 2, let count = Int(parts[0]) else { return nil }
        let rest = String(parts[1])
        if let hash = rest.range(of: "#") {
            let file = String(rest[..<hash.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = "  " + String(rest[hash.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return file.isEmpty ? nil : (count, file, suffix)
        }
        return (count, rest, "")
    }

    /// With a configured gate only entries whose receipt is green for exactly their commit go in.
    internal static func gated(_ entries: [ReleaseQueueEntry], configuration: ReleaseChannelConfiguration)
        -> (included: [ReleaseQueueEntry], skipped: [ReleaseCandidateSkip]) {
        guard configuration.requiresGate else { return (entries, []) }
        var included: [ReleaseQueueEntry] = []
        var skipped: [ReleaseCandidateSkip] = []
        for entry in entries {
            let state = ReleaseGateState(entry, required: true)
            if state == .passed {
                included.append(entry)
            } else {
                skipped.append(ReleaseCandidateSkip(entry, state: state))
            }
        }
        return (included, skipped)
    }
}
