import Foundation

public struct CodexVisibleHistoryCursor: Hashable, Sendable {
    public enum Reader: String, Sendable { case native, rollout, claude }
    public let reader: Reader
    public let value: String

    public init(reader: Reader, value: String) {
        self.reader = reader
        self.value = value
    }
}

public struct CodexVisibleHistoryEntry: Equatable, Sendable {
    public let message: CodexVisibleMessage
    public let recordedAt: Date?

    public init(message: CodexVisibleMessage, recordedAt: Date? = nil) {
        self.message = message
        self.recordedAt = recordedAt
    }
}

/// One chronological page of full visible messages. A cursor means older items remain.
public struct CodexVisibleHistoryPage: Equatable, Sendable {
    public let entries: [CodexVisibleHistoryEntry]
    public let nextCursor: CodexVisibleHistoryCursor?

    public init(entries: [CodexVisibleHistoryEntry], nextCursor: CodexVisibleHistoryCursor?) {
        self.entries = entries
        self.nextCursor = nextCursor
    }
}

public enum CodexVisibleHistoryError: Error, LocalizedError, Sendable {
    case unavailable
    case invalidPagination

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            String(
                localized: "Diese Laufzeit kann den gespeicherten Chatverlauf nicht seitenweise lesen.",
                bundle: .main,
            )
        case .invalidPagination:
            String(localized: "Der Chatverlauf konnte nicht zuverlässig weitergelesen werden.", bundle: .main)
        }
    }
}
