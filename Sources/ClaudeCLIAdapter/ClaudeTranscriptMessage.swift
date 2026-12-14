import Foundation

public extension ClaudeTranscript {
    /// One user or assistant record retained from Claude's native JSONL transcript.
    struct Message: Equatable, Sendable {
        public enum Role: Equatable, Sendable {
            case user
            case assistant
        }

        public let role: Role
        public let text: String
        public let date: Date?
        /// The native JSONL record that wrote this message, when Claude provided one.
        public let recordID: String?
        /// Claude ended its turn with this reply (and may go on later, e.g. toward a goal).
        public var endsTurn = false

        public init(role: Role, text: String, date: Date?, recordID: String? = nil, endsTurn: Bool = false) {
            self.role = role
            self.text = text
            self.date = date
            self.recordID = recordID
            self.endsTurn = endsTurn
        }
    }
}
