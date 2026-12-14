import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Read views of the release channel for the MCP status and the project detail.
/// The lease token never leaves the holder's own lease answer.
public enum ReleaseChannelStatus {
    public static func redacted(_ state: ReleaseChannelState) -> ReleaseChannelState {
        var copy = state
        copy.lease?.token = ""
        return copy
    }

    /// The redacted state; a building candidate also carries `buildActivity` from its build log, so the
    /// status tells a capacity wait (condition, values, measuring time, wait end) from building (TC#43).
    /// Every queue entry carries `gateState` and `gateLabel` (TC#240), the channel `gateRequired` (TC#241).
    /// Without a `configuration` no gate is assumed, as the assembler does without `gateCommand`: a receipt
    /// still shows green or red.
    public static func redactedJSON(_ state: ReleaseChannelState, configuration: ReleaseChannelConfiguration? = nil)
        throws -> Any {
        let object = try JSONSerialization.jsonObject(with: ReleaseChannelStore.encoder.encode(redacted(state)))
        guard var channel = object as? [String: Any] else { return object }
        let required = configuration?.requiresGate ?? false
        channel["gateRequired"] = required
        if var queue = channel["queue"] as? [[String: Any]], queue.count == state.queue.count {
            for index in queue.indices {
                let gate = ReleaseGateState(state.queue[index], required: required)
                queue[index]["gateState"] = gate.rawValue
                queue[index]["gateLabel"] = gate.label
            }
            channel["queue"] = queue
        }
        guard var candidate = channel["candidate"] as? [String: Any],
              let activity = ReleaseBuildActivity.current(state.candidate) else { return channel }
        candidate["buildActivity"] = activity.jsonObject()
        channel["candidate"] = candidate
        return channel
    }
}

/// Compact, UI-ready summary of one project's release channel; `nil` when the project never used it.
public struct ReleaseChannelSummary: Equatable, Sendable {
    public struct Entry: Equatable, Sendable, Identifiable {
        public let id: String
        public let branch: String
        public let commit: String
        public let owner: String
        public let inCandidate: Bool
        public let lastRejection: String?
        /// When the entry was queued, so the view and the queue watch tell how long it waits (TC#212).
        public let enqueuedAt: Date
        /// Gate state for exactly this commit and, when red, at most 20 gate lines (TC#240).
        public var gate: ReleaseGateState = .notRequired
        public var gateFailingLines: [String] = []
    }

    public let holder: String?
    public let leaseExpiresAt: Date?
    public let entries: [Entry]
    public let candidateLabel: String?
    public let candidatePhase: ReleaseCandidate.Phase?
    public let candidateReason: String?
    public let candidateHead: String?
    /// The build's own process, so a killed helper is told apart from a running build (SPAR-AC-9).
    public let candidateProcessID: Int32?
    /// The actor that created the open candidate (`session:<uuid>` for a tile): it delivers its build (#159).
    public let candidateCreatedBy: String?
    /// What a `building` candidate really does: waiting for capacity or building (TC#43).
    public let buildActivity: ReleaseBuildActivity?
    /// Commits on the base that the last delivered candidate does not contain; nil when unknown (TC#212).
    public let undeliveredCommits: Int?
    /// Label and head of the last delivered candidate the backlog is measured against.
    public let deliveredLabel: String?
    public let deliveredHead: String?
    public let baseRef: String?

    public init(
        _ state: ReleaseChannelState, now: Date, buildActivity: ReleaseBuildActivity? = nil,
        undeliveredCommits: Int? = nil, delivery: ReleaseUndeliveredCommits.Delivery? = nil, gateRequired: Bool = false,
    ) {
        let lease = state.activeLease(at: now)
        holder = lease?.holder
        leaseExpiresAt = lease?.expiresAt
        entries = state.queue.map {
            let gate = ReleaseGateState($0, required: gateRequired)
            return Entry(
                id: $0.id, branch: $0.branch, commit: String($0.commit.prefix(8)), owner: $0.owner,
                inCandidate: $0.status == .inCandidate, lastRejection: $0.lastRejection, enqueuedAt: $0.enqueuedAt,
                gate: gate, gateFailingLines: gate == .failed ? $0.gate?.failingLines ?? [] : [],
            )
        }
        candidateLabel = state.candidate?.label
        candidatePhase = state.candidate?.phase
        candidateReason = state.candidate?.reason
        candidateHead = (state.candidate?.build?.builtHead ?? state.candidate?.contentHead).map { String($0.prefix(8)) }
        candidateProcessID = state.candidate?.build?.processID
        candidateCreatedBy = state.candidate?.createdBy
        self.buildActivity = state.candidate?.phase == .building ? buildActivity : nil
        let delivered = ReleaseUndeliveredCommits.valid(ReleaseUndeliveredCommits.delivered(state) ?? delivery)
        self.undeliveredCommits = delivered == nil ? nil : undeliveredCommits
        deliveredLabel = delivered?.label
        deliveredHead = delivered.map { String($0.head.prefix(8)) }
        baseRef = delivered?.baseRef
    }

    /// Reads the channel of the project at `path`; nil when it is no Git project or has no channel yet.
    public static func load(projectPath: String, now: Date = Date()) -> ReleaseChannelSummary? {
        guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: projectPath, isDirectory: true)),
              store.exists, let state = try? store.read() else { return nil }
        return ReleaseChannelSummary(
            state, now: now, buildActivity: ReleaseBuildActivity.current(state.candidate),
            gateRequired: gateRequired(store),
        )
    }

    static func gateRequired(_ store: ReleaseChannelStore) -> Bool {
        (try? ReleaseChannelConfiguration.load(projectRoot: store.projectRoot))?.requiresGate ?? false
    }

    /// Like `load(projectPath:now:)`, plus the commits on the base that no delivery contains (read-only Git).
    /// `remembered` gives the last delivery of the channel at `directory` when its candidate no longer shows it.
    public static func load(
        projectPath: String, executor: any GitCommandExecuting, now: Date = Date(),
        remembered: (_ directory: String) -> ReleaseUndeliveredCommits.Delivery? = { _ in nil },
    ) async -> ReleaseChannelSummary? {
        guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: projectPath, isDirectory: true)),
              store.exists, let state = try? store.read() else { return nil }
        let delivery = ReleaseUndeliveredCommits.delivered(state) ?? remembered(store.directory.path)
        let undelivered = await ReleaseUndeliveredCommits.count(store: store, delivery: delivery, executor: executor)
        return ReleaseChannelSummary(
            state, now: now, buildActivity: ReleaseBuildActivity.current(state.candidate),
            undeliveredCommits: undelivered, delivery: delivery, gateRequired: gateRequired(store),
        )
    }

    /// The candidate's phase as the release view names it; a capacity wait is not shown as `baut`.
    public var candidatePhaseName: String? {
        guard let candidatePhase else { return nil }
        if buildActivity?.state == .waitingForCapacity {
            return "wartet auf Kapazität"
        }
        return switch candidatePhase {
        case .assembling: "wird gemergt"
        case .frozen: "eingefroren"
        case .building: "baut"
        case .built: "gebaut"
        case .rejected: "zurückgewiesen"
        case .delivered: "geliefert"
        }
    }

    /// The detail line under the candidate: the wait's condition, values, time and end, or the phase.
    public func buildActivityLine(timeZone: TimeZone = .current) -> String? {
        buildActivity?.summary(timeZone: timeZone)
    }

    public var isIdle: Bool {
        holder == nil && entries.isEmpty && (candidatePhase == nil || candidatePhase == .delivered)
            && (undeliveredCommits ?? 0) == 0
    }

    /// Why this channel binds the project (SPAR-AC-9): a held lease, or a candidate whose build is
    /// really running. A candidate left `building` by a killed helper has neither and binds nothing,
    /// so a `kill -9` never locks every control stop; the caller supplies the process check.
    public func deliveryReason(project: String, buildRunning: Bool) -> String? {
        if let holder {
            return "Für \(project) hält \(holder) den Release-Kanal."
        }
        if candidatePhase == .building, buildRunning {
            return "Für \(project) läuft der Bau des Kandidaten \(candidateLabel ?? "-")."
        }
        return nil
    }

    /// Why this channel binds the one `actor` (#159): it holds the lease, or it created the candidate whose
    /// build really runs. Another actor's delivery binds nothing here: a control step on one tile cuts off
    /// only that tile's own delivery.
    public func deliveryReason(of actor: String, project: String, buildRunning: Bool) -> String? {
        if let holder, holder == actor {
            return "Für \(project) hält \(holder) den Release-Kanal."
        }
        guard candidateCreatedBy == actor, candidatePhase == .building, buildRunning else { return nil }
        return "Für \(project) läuft der Bau des Kandidaten \(candidateLabel ?? "-")."
    }
}
