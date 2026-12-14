import Foundation

/// A session's own task list, as its CLI keeps it (Claude Code's task tools, a Codex plan). The
/// Cockpit only mirrors it: it never writes into the list and keeps no to-do store of its own.
public struct SessionChecklist: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case pending
        case active
        case done
    }

    public struct Item: Codable, Equatable, Sendable, Identifiable {
        /// The CLI's own ID ("3"), or the position for lists without IDs.
        public let id: String
        public let title: String
        /// What the item reads while it runs ("Lege Dateien an").
        public let activeTitle: String?
        public let state: State
        public let blockedBy: [String]

        public init(id: String, title: String, activeTitle: String? = nil, state: State, blockedBy: [String] = []) {
            self.id = id
            self.title = title
            self.activeTitle = activeTitle
            self.state = state
            self.blockedBy = blockedBy
        }
    }

    /// The open provider ID (ADR 0025).
    public let provider: RuntimeProviderID
    /// In the CLI's order.
    public let items: [Item]
    /// When the CLI last wrote the list, never the time it was read.
    public let changedAt: Date
    /// Set once every item was done and the CLI cleared its files: the list is kept as finished.
    public var completedAt: Date?

    public init(provider: RuntimeProviderID, items: [Item], changedAt: Date, completedAt: Date? = nil) {
        self.provider = provider
        self.items = items
        self.changedAt = changedAt
        self.completedAt = completedAt
    }

    public var done: Int {
        items.count { $0.state == .done }
    }

    public var total: Int {
        items.count
    }

    public var activeItem: Item? {
        items.first { $0.state == .active }
    }

    public var isComplete: Bool {
        !items.isEmpty && done == total
    }
}
