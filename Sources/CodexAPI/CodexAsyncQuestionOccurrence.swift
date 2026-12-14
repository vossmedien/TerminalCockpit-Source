import CryptoKit
import Foundation

/// Transient native question content; it does not authorize a blocking terminal response.
public struct CodexAsyncQuestionOccurrence: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let toolName = "request_user_input_async"
    public static let maximumTitleBytes = 16 * 1024
    public static let maximumOptions = 16
    public static let maximumOptionBytes = 4 * 1024
    public let threadID: String
    public let originatingTurnID: String
    public let toolCallID: String
    public let questionIndex: Int
    public let questionItemID: String
    public let occurrenceID: String
    /// Exact thread/turn/call/index metadata, without transport capabilities.
    public let sourceKey: String
    /// Exact native question content for presentation; never identity or automatic persistence.
    public let title: String
    public let options: [String]
    /// The timestamp of the complete original rollout call, never a later read's clock.
    /// Live item events omit a timestamp: their issuedAt remains nil, capturedAt is local observation time.
    /// Nil is unknown; it neither grants live authority nor changes the native identity.
    public let issuedAt: Date?
    /// Observation time, never part of native identity.
    public let capturedAt: Date

    public init?(
        threadID: String, originatingTurnID: String, toolCallID: String, questionIndex: Int,
        title: String, options: [String] = [],
        capturedAt: Date = Date(), issuedAt: Date? = nil,
    ) {
        guard [threadID, originatingTurnID, toolCallID].allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 4096 && !$0.utf8.contains(0)
        }), (0 ..< 64).contains(questionIndex),
        !title.isEmpty, title.utf8.count <= Self.maximumTitleBytes,
        issuedAt.map(\.timeIntervalSince1970.isFinite) ?? true,
        options.count <= Self.maximumOptions, options.allSatisfy({ $0.utf8.count <= Self.maximumOptionBytes }),
        let data = try? JSONSerialization.data(
            withJSONObject: [Self.toolName, toolCallID, questionIndex], options: .withoutEscapingSlashes,
        ), let itemID = String(data: data, encoding: .utf8),
        let source = try? JSONSerialization.data(
            withJSONObject: ["codex-async-question/v1", threadID, originatingTurnID, toolCallID, questionIndex],
            options: .withoutEscapingSlashes,
        ), let sourceKey = String(data: source, encoding: .utf8) else { return nil }
        self.threadID = threadID
        self.originatingTurnID = originatingTurnID
        self.toolCallID = toolCallID
        self.questionIndex = questionIndex
        self.title = title
        self.options = options
        questionItemID = itemID
        self.sourceKey = sourceKey
        let canonical = [threadID, originatingTurnID, itemID].map { "\($0.utf8.count):" + $0 }.joined()
        occurrenceID = "codex-async-question|" + SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
        self.capturedAt = capturedAt
        self.issuedAt = issuedAt
    }

    /// Ordinary descriptions expose metadata only, including when nested inside a snapshot.
    public var description: String {
        "CodexAsyncQuestionOccurrence(occurrenceID: \(occurrenceID), questionIndex: \(questionIndex))"
    }

    public var debugDescription: String {
        description
    }
}
