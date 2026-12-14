import CodexAppServerProtocol
import CryptoKit
import Foundation

/// Identity metadata from a native server request. Prompt text and answers stay with Codex.
public struct AppServerPendingQuestion: Equatable, Sendable {
    public enum Kind: String, Sendable { case input, approval }

    public let threadID: String
    public let turnID: String
    public let itemID: String
    public let approvalID: String?
    public let kind: Kind
    public let occurrenceID: String
    let requestID: JSONRPCRequestID

    init?(_ notification: AppServerNotification) {
        guard let requestID = notification.requestID,
              let fields = notification.params?.objectValue,
              let threadID = Self.identifier(fields["threadId"]),
              let turnID = Self.identifier(fields["turnId"]),
              let itemID = Self.identifier(fields["itemId"]),
              let kind = Self.kind(notification.method, fields: fields)
        else { return nil }
        let approvalID = Self.identifier(fields["approvalId"])
        if let value = fields["approvalId"], value != .null, approvalID == nil {
            return nil
        }
        self.requestID = requestID
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.approvalID = approvalID
        self.kind = kind
        occurrenceID = Self.identity([threadID, turnID, notification.method, itemID, approvalID ?? ""])
    }

    /// Native requestUserInput uses its tool call ID as itemId, including local CLI rollouts.
    public static func inputOccurrenceID(threadID: String, turnID: String, callID: String) -> String? {
        guard [threadID, turnID, callID].allSatisfy({ identifier(.string($0)) != nil }) else { return nil }
        return identity([threadID, turnID, "item/tool/requestUserInput", callID, ""])
    }

    private static func identity(_ parts: [String]) -> String {
        let canonical = parts.map { "\($0.utf8.count):" + $0 }.joined()
        return "codex-request|" + SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func kind(_ method: String, fields: [String: JSONValue]) -> Kind? {
        switch method {
        case "item/tool/requestUserInput":
            // Nonblocking requests do not identify the terminal's current waiting dialog.
            fields["isBlocking"] == .bool(false) ? nil : .input
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval",
             "item/permissions/requestApproval": .approval
        default: nil
        }
    }

    private static func identifier(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue, !text.isEmpty,
              text.utf8.count <= 4096, !text.utf8.contains(0) else { return nil }
        return text
    }
}

/// A bounded metadata projection of requests observed on this exact native connection.
struct AppServerQuestionRequests {
    private var pending: [JSONRPCRequestID: AppServerPendingQuestion] = [:]
    private var resolved: [AppServerPendingQuestion] = []
    private var isOverflowed = false
    private let limit = 200

    mutating func observe(_ notification: AppServerNotification) {
        if let question = AppServerPendingQuestion(notification) {
            guard !isOverflowed else { return }
            if pending.count >= limit, pending[question.requestID] == nil {
                pending.removeAll(); isOverflowed = true; return
            }
            pending[question.requestID] = question
        } else if notification.method == "serverRequest/resolved",
                  let fields = notification.params?.objectValue,
                  let threadID = fields["threadId"]?.stringValue,
                  let requestID = try? fields["requestId"]?.decode(JSONRPCRequestID.self),
                  let question = pending[requestID], question.threadID == threadID {
            finish(question)
        } else if ["turn/completed", "turn/interrupted"].contains(notification.method),
                  let fields = notification.params?.objectValue,
                  let threadID = fields["threadId"]?.stringValue,
                  let turnID = fields["turn"]?.objectValue?["id"]?.stringValue
                  ?? fields["turnId"]?.stringValue {
            let cleared = pending.values.filter { $0.threadID == threadID && $0.turnID == turnID }
            for question in cleared {
                finish(question)
            }
        }
    }

    func waiting(threadID: String, turnID: String, kind: AppServerPendingQuestion.Kind)
        -> AppServerPendingQuestion? {
        guard !isOverflowed else { return nil }
        let matches = pending.values.filter { $0.threadID == threadID && $0.turnID == turnID && $0.kind == kind }
        return matches.count == 1 ? matches.first : nil
    }

    func resolvedIDs(threadID: String) -> [String] {
        Array(Set(resolved.filter { $0.threadID == threadID }.map(\.occurrenceID))).sorted()
    }

    private mutating func finish(_ question: AppServerPendingQuestion) {
        pending[question.requestID] = nil
        if !resolved.contains(where: { $0.occurrenceID == question.occurrenceID }) {
            resolved.append(question)
        }
        if resolved.count > limit {
            resolved.removeFirst(resolved.count - limit)
        }
    }
}
