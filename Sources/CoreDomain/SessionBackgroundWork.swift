import Foundation

/// What a session runs besides its turn: background shells, monitors, subagents and workflow runs,
/// the same for every provider. Finished items stay for a while so they can still be opened.
public struct SessionBackgroundWork: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case shell
        case monitor
        case subagent
        case workflow
        /// Work only the runtime's own display names, e.g. a plugin monitor.
        case external
    }

    public enum State: String, Sendable {
        case running
        /// Known, not working now, and not ended: a native child that waits for its next task.
        case idle
        /// The native thread catalog did not load a usable state.
        case unknown
        case finished
        case failed
        case stopped
        case expired
    }

    public struct Item: Equatable, Sendable, Identifiable {
        public let id: String
        public var kind: Kind
        public var label: String
        public var startedAt: Date?
        public var lastEventAt: Date?
        public var lastEvent: String?
        public var state: State
        /// The workflow run an agent belongs to.
        public var parentID: String?
        /// The agent's own transcript.
        public var transcript: URL?
        /// Where a shell or monitor writes its output.
        public var output: URL?
        public var role: String?
        public var model: String?
        /// The shell command a shell or monitor runs, when the source names it.
        public var command: String?

        public init(
            id: String, kind: Kind, label: String, startedAt: Date? = nil, lastEventAt: Date? = nil,
            lastEvent: String? = nil, state: State = .running, parentID: String? = nil, transcript: URL? = nil,
            output: URL? = nil, role: String? = nil, model: String? = nil, command: String? = nil,
        ) {
            self.id = id
            self.kind = kind
            self.label = label
            self.startedAt = startedAt
            self.lastEventAt = lastEventAt
            self.lastEvent = lastEvent
            self.state = state
            self.parentID = parentID
            self.transcript = transcript
            self.output = output
            self.role = role
            self.model = model
            self.command = command
        }

        public var isRunning: Bool {
            state == .running
        }

        /// Finished, failed, stopped or expired: it will not work again by itself.
        public var hasEnded: Bool {
            [.finished, .failed, .stopped, .expired].contains(state)
        }

        /// A subagent or a workflow run of subagents, as opposed to a shell or monitor.
        public var isAgent: Bool {
            kind == .subagent || kind == .workflow
        }
    }

    /// How long a finished item stays listed.
    public static let retention: TimeInterval = 10 * 60

    public var items: [Item]
    /// When the source last looked, not when something last changed.
    public var capturedAt: Date
    /// The source's last look may be outdated, e.g. a runtime that stopped answering.
    public var isStale: Bool
    /// The source knows more, older items than it listed.
    public var hasMore: Bool

    public init(items: [Item] = [], capturedAt: Date = Date(), isStale: Bool = false, hasMore: Bool = false) {
        self.items = items
        self.capturedAt = capturedAt
        self.isStale = isStale
        self.hasMore = hasMore
    }

    /// `capturedAt` records when the source last polled, not a content change; excluding it keeps
    /// `@Observable` subscribers quiet when background work is unchanged across 5 s ticks.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items && lhs.isStale == rhs.isStale && lhs.hasMore == rhs.hasMore
    }

    public var running: [Item] {
        items.filter(\.isRunning)
    }

    /// Running subagents, and running workflows none of whose agents is known to run yet.
    public var runningSubagents: Int {
        let running = running
        let busyRuns = Set(running.compactMap(\.parentID))
        return running.count { $0.kind == .subagent || ($0.kind == .workflow && !busyRuns.contains($0.id)) }
    }

    /// Running shells, monitors and work only the runtime's display names.
    public var runningBackground: Int {
        running.count { !$0.isAgent }
    }

    /// Both sources' items; an item both know keeps this one's version.
    public func merging(_ other: Self) -> Self {
        let known = Set(items.map(\.id))
        return .init(
            items: items + other.items.filter { !known.contains($0.id) },
            capturedAt: max(capturedAt, other.capturedAt),
            isStale: isStale || other.isStale,
            hasMore: hasMore || other.hasMore,
        )
    }
}
