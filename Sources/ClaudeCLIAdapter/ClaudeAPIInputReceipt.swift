import Foundation

/// Identity of one native AskUserQuestion page; no question text or answer is persisted here.
public struct ClaudeAPIQuestion: Codable, Equatable, Sendable {
    public let requestID: String
    public let toolUseID: String
    public let index: Int
    public let digest: String

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id", toolUseID = "tool_use_id", index, digest
    }

    public func key(instance: UUID) -> String {
        [instance.uuidString, requestID, toolUseID, String(index), digest].joined(separator: "|")
    }

    static func read(_ value: Any?) -> Self? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let result = try? JSONDecoder().decode(Self.self, from: data),
              !result.requestID.isEmpty, !result.toolUseID.isEmpty, result.index >= 0,
              result.digest.count == 64 else { return nil }
        return result
    }
}

public struct ClaudeAPIQuestionAcceptance: Equatable, Sendable {
    public let question: ClaudeAPIQuestion
    public let id: UUID
    public let digest: String

    static func read(_ value: Any?) -> Self? {
        guard let value = value as? [String: Any], let question = ClaudeAPIQuestion.read(value["question"]),
              let id = (value["id"] as? String).flatMap(UUID.init(uuidString:)),
              let digest = value["digest"] as? String, digest.count == 64 else { return nil }
        return .init(question: question, id: id, digest: digest)
    }
}

/// A complete draft, native stdin admission, or a bound question answer in this console instance.
public struct ClaudeAPIInputReceipt: Equatable, Sendable {
    public let instanceID: UUID
    public let ready: Bool
    public let draftDigest: String?
    public let submittedDigest: String?
    public let acceptedID: UUID?
    public let acceptedDigest: String?
    public var question: ClaudeAPIQuestion?
    public var questionReady = false
    public var answeredQuestion: ClaudeAPIQuestionAcceptance?

    public func confirms(_ digest: String, after baseline: Self) -> Bool {
        instanceID == baseline.instanceID && acceptedID != nil && acceptedID != baseline.acceptedID
            && acceptedDigest == digest
    }

    public func confirmsQuestion(_ id: UUID, digest: String, after baseline: Self) -> Bool {
        instanceID == baseline.instanceID && answeredQuestion?.id == id
            && answeredQuestion?.id != baseline.answeredQuestion?.id
            && answeredQuestion?.question == baseline.question && answeredQuestion?.digest == digest
    }
}
