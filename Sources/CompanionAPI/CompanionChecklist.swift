import Foundation

/// A session's own task list as the iPhone shows it: titles and states only, never descriptions.
/// States are strings, so a state a later Mac adds never breaks an older iPhone.
public struct CompanionChecklist: Codable, Equatable, Sendable {
    /// Long task titles and long lists stay whole; the iPhone wraps them.
    public static let maximumTitleLength = 500
    public static let maximumItems = 150

    public struct Item: Codable, Equatable, Sendable {
        public let title: String
        /// "pending", "active" or "done"; anything else reads as pending.
        public let state: String

        public init(title: String, state: String) {
            self.title = String(title.prefix(CompanionChecklist.maximumTitleLength))
            self.state = state
        }

        public var isDone: Bool {
            state == "done"
        }

        public var isActive: Bool {
            state == "active"
        }
    }

    public let items: [Item]
    /// What the running task does now ("Lege Dateien an").
    public let activeTitle: String?
    public let completedAt: Date?

    public init(items: [Item], activeTitle: String?, completedAt: Date?) {
        self.items = Array(items.prefix(Self.maximumItems))
        self.activeTitle = activeTitle.map { String($0.prefix(Self.maximumTitleLength)) }
        self.completedAt = completedAt
    }

    public var done: Int {
        items.count(where: \.isDone)
    }

    public var total: Int {
        items.count
    }

    public var isComplete: Bool {
        !items.isEmpty && done == total
    }
}
