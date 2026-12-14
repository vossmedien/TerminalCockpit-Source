import CodexAPI
import CoreFoundation
import Foundation

/// Retains bounded historical calls and their exact native user-reply reference observations.
/// A pending historical call is not proof of a live nonblocking server request.
struct NativeAsyncQuestionProjection {
    struct LiveServerRequest {
        let occurrences: [CodexAsyncQuestionOccurrence]
        let questionIDs: Set<String>
    }

    let threadID: String
    private var known: [String: CodexAsyncQuestionOccurrence] = [:]
    private var pending: [String: CodexAsyncQuestionOccurrence] = [:]
    private(set) var resolvedOccurrenceIDs: [String] = []
    private(set) var closedOccurrenceIDs: [String] = []
    private(set) var resolvedReplies: [String: String] = [:]
    private var isValid = true
    private var liveTurnID: String?
    private var liveTurnClosed = false

    var isComplete: Bool {
        isValid
    }

    init(threadID: String) {
        self.threadID = threadID
    }

    var pendingQuestions: [CodexAsyncQuestionOccurrence] {
        ordered(pending)
    }

    /// Where a reply goes: Codex takes it "as a new user message" (`request_user_input_async`), so it
    /// steers the turn running now, whichever asked, or starts the next one when none runs.
    enum ReplyTurn: Equatable {
        case steer(String)
        case start
    }

    var replyTurn: ReplyTurn {
        guard let liveTurnID, !liveTurnClosed else { return .start }
        return .steer(liveTurnID)
    }

    var observedQuestions: [CodexAsyncQuestionOccurrence] {
        ordered(known)
    }

    private func ordered(_ questions: [String: CodexAsyncQuestionOccurrence]) -> [CodexAsyncQuestionOccurrence] {
        questions.values.sorted {
            $0.toolCallID == $1.toolCallID ? $0.questionIndex < $1.questionIndex : $0.toolCallID < $1.toolCallID
        }
    }

    /// Called exclusively for new notifications from the bound connection, never resume
    /// results or rollout rows. A completed user message is committed native reply evidence.
    mutating func observeLive(method: String, params: [String: Any], now: Date = Date()) {
        guard params["threadId"] as? String == threadID else { return }
        if observeLiveLifecycle(method: method, params: params) {
            return
        }
        guard isValid, ["item/started", "item/completed"].contains(method),
              let item = params["item"] as? [String: Any], let turnID = params["turnId"] as? String else { return }
        if liveTurnID == nil {
            liveTurnID = turnID
        }
        // A committed reply names its exact question item, in whichever turn it landed: the one that
        // starts for it may be seen only after the answer path reads its user message (#166).
        if method == "item/completed", item["type"] as? String == "userMessage",
           let content = item["content"] as? [[String: Any]] {
            let texts = content.filter { $0["type"] as? String == "text" }.map {
                ["type": "input_text", "text": $0["text"] ?? ""]
            }
            observeReply(["content": texts])
            return
        }
        guard liveTurnID == turnID, !liveTurnClosed else { return }
        if item["type"] as? String == "agentMessage", item["delivery"] as? String == "async",
           let callID = item["id"] as? String, let questions = item["questions"] as? [[String: Any]],
           let data = try? JSONSerialization.data(withJSONObject: ["questions": questions]),
           let arguments = String(data: data, encoding: .utf8) {
            observe([
                "type": "function_call", "name": CodexAsyncQuestionOccurrence.toolName,
                "call_id": callID, "arguments": arguments,
            ], originatingTurnID: turnID, capturedAt: now)
        }
    }

    /// The async tool returns at once and its reply comes "as a new user message": a question stays open
    /// past the end of the turn that asked it and into the next one (#166, 27.11.2026: closed at its turn's
    /// end, the lead found nothing to answer). Only its reply, its thread's closure or the end of this
    /// connection (`NativeQuestionConnection`) end it; a finished turn's items never come back.
    private mutating func observeLiveLifecycle(method: String, params: [String: Any]) -> Bool {
        if method == "turn/started", let turn = params["turn"] as? [String: Any],
           let turnID = turn["id"] as? String, !turnID.isEmpty, turnID != liveTurnID {
            liveTurnID = turnID; liveTurnClosed = false
            known = pending; isValid = true
            return true
        }
        guard isValid else { return true }
        if method == "thread/closed" {
            closedOccurrenceIDs.append(contentsOf: pending.values.map(\.occurrenceID))
            closedOccurrenceIDs = Array(closedOccurrenceIDs.suffix(200))
            pending.removeAll()
            liveTurnClosed = true
            return true
        }
        if method == "turn/completed", let turn = params["turn"] as? [String: Any],
           let turnID = turn["id"] as? String,
           let status = turn["status"] as? String, ["completed", "interrupted", "failed"].contains(status) {
            if liveTurnID == turnID {
                liveTurnClosed = true
            }
            return true
        }
        return false
    }

    mutating func observe(
        _ payload: [String: Any], originatingTurnID: String?, issuedAt: Date? = nil,
        capturedAt: Date = Date(),
    ) {
        guard isValid else { return }
        if payload["type"] as? String == "function_call",
           payload["name"] as? String == CodexAsyncQuestionOccurrence.toolName {
            if !observeCall(payload, originatingTurnID: originatingTurnID, issuedAt: issuedAt, capturedAt: capturedAt) {
                // An incomplete async projection cannot suppress an unrelated blocking question.
                isValid = false
                known.removeAll()
                pending.removeAll()
                resolvedOccurrenceIDs.removeAll()
                closedOccurrenceIDs.removeAll()
                resolvedReplies.removeAll()
            }
            return
        }
        if payload["type"] as? String == "message", payload["role"] as? String == "user" {
            observeReply(payload)
        }
        // Tool ACKs and turn completion are deliberately not resolution evidence.
    }

    private mutating func observeCall(
        _ payload: [String: Any], originatingTurnID: String?, issuedAt: Date?,
        capturedAt: Date,
    ) -> Bool {
        guard let turnID = originatingTurnID, let callID = payload["call_id"] as? String,
              let arguments = payload["arguments"] as? String, arguments.utf8.count <= 256 * 1024,
              let data = arguments.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let questions = args["questions"] as? [[String: Any]],
              !questions.isEmpty, questions.count <= 64,
              questions.allSatisfy(Self.validQuestion) else { return false }
        let occurrences: [CodexAsyncQuestionOccurrence] = questions.indices.compactMap { index in
            guard let title = questions[index]["title"] as? String else { return nil }
            return CodexAsyncQuestionOccurrence(
                threadID: threadID, originatingTurnID: turnID, toolCallID: callID, questionIndex: index,
                title: title, options: questions[index]["options"] as? [String] ?? [],
                capturedAt: capturedAt, issuedAt: issuedAt,
            )
        }
        guard occurrences.count == questions.count else { return false }
        let previous = known.values.filter { $0.toolCallID == callID }
        if !previous.isEmpty {
            return Set(previous.map(\.occurrenceID)) == Set(occurrences.map(\.occurrenceID))
        }
        // More than 200 tracked questions on one connection (or one historical projection) fail closed.
        // A new native turn keeps only the open ones (#166), without reopening completed turn identities.
        guard known.count + occurrences.count <= 200 else { return false }
        for occurrence in occurrences {
            known[occurrence.questionItemID] = occurrence
            pending[occurrence.questionItemID] = occurrence
        }
        return true
    }

    private static func validQuestion(_ question: [String: Any]) -> Bool {
        guard let title = question["title"] as? String, !title.isEmpty else { return false }
        if let options = question["options"], !(options is NSNull) {
            return options is [String]
        }
        return true
    }

    private mutating func observeReply(_ payload: [String: Any]) {
        guard let content = payload["content"] as? [[String: Any]] else { return }
        for item in content where item["type"] as? String == "input_text" {
            guard let text = item["text"] as? String, text.utf8.count <= 256 * 1024,
                  let replies = Self.replies(text) else { continue }
            for reply in replies {
                guard reply["answer"] is String,
                      let itemID = reply["questionItemId"] as? String,
                      let key = Self.canonicalItemID(itemID),
                      let occurrence = pending.removeValue(forKey: key) else { continue }
                resolvedOccurrenceIDs.append(occurrence.occurrenceID)
                resolvedReplies[occurrence.occurrenceID] = text
            }
        }
        resolvedOccurrenceIDs = Array(resolvedOccurrenceIDs.suffix(200))
        let retained = Set(resolvedOccurrenceIDs)
        resolvedReplies = resolvedReplies.filter { retained.contains($0.key) }
    }

    private static func replies(_ text: String) -> [[String: Any]]? {
        let prefix = "<send_user_message_question_reply>"
        let suffix = "</send_user_message_question_reply>"
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix), trimmed.hasSuffix(suffix) else { return nil }
        let inner = trimmed.dropFirst(prefix.count).dropLast(suffix.count)
        guard let data = String(inner).data(using: .utf8),
              let replies = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !replies.isEmpty, replies.count <= 200 else { return nil }
        return replies
    }

    private static func canonicalItemID(_ itemID: String) -> String? {
        guard itemID.utf8.count <= 16384, let data = itemID.data(using: .utf8),
              let parts = try? JSONSerialization.jsonObject(with: data) as? [Any], parts.count == 3,
              parts[0] as? String == CodexAsyncQuestionOccurrence.toolName,
              let callID = parts[1] as? String, !callID.isEmpty, callID.utf8.count <= 4096,
              !callID.utf8.contains(0), let index = parts[2] as? NSNumber,
              CFGetTypeID(index) != CFBooleanGetTypeID(),
              (0 ..< 64).contains(index.intValue), index.doubleValue == Double(index.intValue),
              let canonical = try? JSONSerialization.data(
                  withJSONObject: [CodexAsyncQuestionOccurrence.toolName, callID, index.intValue],
                  options: .withoutEscapingSlashes,
              ) else { return nil }
        return String(data: canonical, encoding: .utf8)
    }
}

extension NativeAsyncQuestionProjection {
    /// A nonblocking server request is live only on the connection which received its original
    /// JSON-RPC request. The caller retains that request identity for exact closure; this projection
    /// retains only the display occurrence and never manufactures a reply from history.
    mutating func observeLiveServerRequest(params: [String: Any], now: Date = Date()) -> LiveServerRequest? {
        guard isValid,
              let request = NativeAsyncServerRequestParser.parse(params: params, threadID: threadID, now: now)
        else { return nil }
        let occurrences = request.occurrences
        let existing = occurrences.compactMap { known[$0.questionItemID] }
        if !existing.isEmpty {
            guard existing.count == occurrences.count,
                  zip(existing.sorted(by: { $0.questionIndex < $1.questionIndex }), occurrences).allSatisfy({
                      $0.occurrenceID == $1.occurrenceID && $0.title == $1.title && $0.options == $1.options
                  }) else { return nil }
            return .init(occurrences: existing, questionIDs: request.questionIDs)
        }
        guard known.count + occurrences.count <= 200 else { return nil }
        for occurrence in occurrences {
            known[occurrence.questionItemID] = occurrence
            pending[occurrence.questionItemID] = occurrence
        }
        return request
    }

    mutating func closeLiveOccurrences(_ occurrenceIDs: Set<String>) {
        guard !occurrenceIDs.isEmpty else { return }
        let closing = pending.values.filter { occurrenceIDs.contains($0.occurrenceID) }
        for occurrence in closing {
            pending[occurrence.questionItemID] = nil
            closedOccurrenceIDs.append(occurrence.occurrenceID)
        }
        closedOccurrenceIDs = Array(closedOccurrenceIDs.suffix(200))
    }
}
