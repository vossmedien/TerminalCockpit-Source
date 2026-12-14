import Foundation

extension ClaudeTranscript {
    enum NativeTurnEvent: Equatable, Sendable {
        case user(recordID: String?, date: Date?, isPrompt: Bool)
        case assistant(recordID: String?, text: String?, date: Date?, endsTurn: Bool, isSynthetic: Bool)
        case turnDuration(date: Date?)
        /// A prompt submitted during a turn: Claude records it as a `queued_command` attachment, never as
        /// a user record, and answers it in the running turn (PTY probe with Claude Code 2.1.304).
        case queuedPrompt(recordID: String?)
    }

    /// Transcript-native evidence for one exact Claude user record.
    public struct NativeTurn: Equatable, Sendable {
        public enum Lookup: Equatable, Sendable {
            case found
            case missing
            case searchLimited
        }

        public enum Status: Equatable, Sendable {
            case inProgress
            case completed
            case interrupted
            case unknown
        }

        public enum Coverage: Equatable, Sendable {
            case complete
            case tailTruncated
            case turnOutOfReach
        }

        public let inputRecordID: String
        public let assistantRecordID: String?
        public let assistantText: String?
        public let status: Status
        public let lookup: Lookup
        public let endedAt: Date?
        public let excerptClipped: Bool
        public let coverage: Coverage

        init(
            inputRecordID: String, assistantRecordID: String?, assistantText: String?, status: Status,
            lookup: Lookup, endedAt: Date?, excerptClipped: Bool, coverage: Coverage,
        ) {
            self.inputRecordID = inputRecordID
            self.assistantRecordID = assistantRecordID
            self.assistantText = assistantText
            self.status = status
            self.lookup = lookup
            self.endedAt = endedAt
            self.excerptClipped = excerptClipped
            self.coverage = coverage
        }
    }
}
