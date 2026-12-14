import Foundation

public enum CodexNativeTurnResultLookup: String, Sendable {
    case found, missing, searchLimited
}

public enum CodexNativeTurnResultStatus: String, Sendable {
    case inProgress, completed, interrupted, failed, unknown
}

public enum CodexNativeTurnAnswerCoverage: String, Sendable {
    case explicitFinal, legacyUnphased, none
}

public struct CodexNativeTurnAnswer: Equatable, Sendable {
    public let text: String
    public let coverage: CodexNativeTurnAnswerCoverage
    public let clipped: Bool

    public init(text: String, coverage: CodexNativeTurnAnswerCoverage, clipped: Bool) {
        self.text = text
        self.coverage = coverage
        self.clipped = clipped
    }
}

/// Native output for one accepted turn. Completion is submission evidence, never task validation.
public struct CodexNativeTurnResult: Equatable, Sendable {
    public let threadID: String
    public let turnID: String
    public let lookup: CodexNativeTurnResultLookup
    public let status: CodexNativeTurnResultStatus
    public let response: CodexNativeTurnAnswer?
    public let startedAt: Int64?
    public let completedAt: Int64?
    public let observedAt: Date

    public var answer: String? {
        response?.text
    }

    public var answerCoverage: CodexNativeTurnAnswerCoverage {
        response?.coverage ?? .none
    }

    public var answerClipped: Bool {
        response?.clipped ?? false
    }

    public init(
        threadID: String, turnID: String, lookup: CodexNativeTurnResultLookup,
        status: CodexNativeTurnResultStatus = .unknown, response: CodexNativeTurnAnswer? = nil,
        startedAt: Int64? = nil, completedAt: Int64? = nil, observedAt: Date = Date(),
    ) {
        self.threadID = threadID
        self.turnID = turnID
        self.lookup = lookup
        self.status = status
        self.response = response
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.observedAt = observedAt
    }
}

public protocol CodexNativeTurnResultReading: Sendable {
    func nativeTurnResult(threadID: String, turnID: String) async throws -> CodexNativeTurnResult
}
