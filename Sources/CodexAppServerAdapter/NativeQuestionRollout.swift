import CodexAPI
import CodexAppServerClient
import Foundation

/// Reads native identity metadata only. A prompt or a timestamp never identifies a question.
enum NativeQuestionRollout {
    static let maximumBytes = 8 * 1024 * 1024
    static let maximumHeaderBytes = 1024 * 1024

    struct Capture: Sendable {
        let snapshot: CodexNativeWaitingSnapshot
        let hasCompleteTail: Bool
    }

    static func read(file: URL, sessions: URL, threadID: String) throws -> CodexNativeWaitingSnapshot? {
        try capture(file: file, sessions: sessions, threadID: threadID)?.snapshot
    }

    static func capture(file: URL, sessions: URL, threadID: String) throws -> Capture? {
        let source = file.standardizedFileURL.resolvingSymlinksInPath()
        let root = sessions.standardizedFileURL.resolvingSymlinksInPath()
        guard source.path.hasPrefix(root.path + "/"), source.pathExtension == "jsonl" else { return nil }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        guard let header = try readHeader(handle),
              let event = object(header), event["type"] as? String == "session_meta",
              let payload = event["payload"] as? [String: Any], payload["id"] as? String == threadID
        else { return nil }
        let size = try handle.seekToEnd()
        let offset = size > UInt64(maximumBytes) ? size - UInt64(maximumBytes) : 0
        try handle.seek(toOffset: offset)
        guard var data = try handle.read(upToCount: maximumBytes), !data.isEmpty else { return nil }
        let hasCompleteTail = data.last == 0x0A
        if offset > 0 {
            guard let end = data.firstIndex(of: 0x0A) else { return nil }
            data = Data(data[data.index(after: end)...])
        }
        // A concurrent append can leave the last record incomplete; it cannot prove an answer.
        if data.last != 0x0A {
            guard let end = data.lastIndex(of: 0x0A) else { return nil }
            data = Data(data[...end])
        }
        guard let snapshot = snapshot(data: data, threadID: threadID) else { return nil }
        return Capture(snapshot: snapshot, hasCompleteTail: hasCompleteTail)
    }

    private static func readHeader(_ handle: FileHandle) throws -> Data? {
        var data = Data()
        while data.count < maximumHeaderBytes {
            guard let chunk = try handle.read(upToCount: min(4096, maximumHeaderBytes - data.count)),
                  !chunk.isEmpty else { return nil }
            data.append(chunk)
            if let end = data.firstIndex(of: 0x0A) {
                return Data(data[..<end])
            }
        }
        return nil
    }

    static func snapshot(data: Data, threadID: String) -> CodexNativeWaitingSnapshot? {
        var projection = NativeQuestionRolloutProjection(threadID: threadID)
        let lines = data.split(separator: 0x0A)
        for (index, line) in lines.enumerated() {
            guard let event = object(Data(line)) else { return nil }
            let hasCompleteLine = data.last == 0x0A || index < lines.count - 1
            guard projection.observe(event, hasCompleteLine: hasCompleteLine) else { return nil }
        }
        return projection.snapshot
    }

    static func object(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private struct NativeQuestionRolloutProjection {
    let threadID: String
    var turnID: String?
    var activeTurnID: String?
    var endedTurnID: String?
    var previousEndedTurnID: String?
    var pendingPredecessorID: String?
    var completedTurnIDs: Set<String> = []
    var pending: [String: CodexNativeWaitingOccurrence] = [:]
    var resolved: [String] = []
    var asyncQuestions: NativeAsyncQuestionProjection
    var userInputs = NativeUserInputProjection()

    init(threadID: String) {
        self.threadID = threadID
        asyncQuestions = .init(threadID: threadID)
    }

    var snapshot: CodexNativeWaitingSnapshot {
        .init(
            threadID: threadID, pending: pending.count == 1 ? pending.values.first : nil,
            resolvedOccurrenceIDs: resolved,
            pendingAsyncQuestions: asyncQuestions.pendingQuestions,
            resolvedAsyncOccurrenceIDs: asyncQuestions.resolvedOccurrenceIDs,
            observedAsyncQuestions: asyncQuestions.observedQuestions,
            recentUserInputs: userInputs.inputs, activeTurnID: activeTurnID,
            endedTurnID: endedTurnID,
            previousEndedTurnID: previousEndedTurnID,
            hasTurnActivityEvidence: activeTurnID != nil || endedTurnID != nil,
        )
    }

    mutating func observe(_ event: [String: Any], hasCompleteLine: Bool) -> Bool {
        if hasCompleteLine {
            userInputs.observe(event)
        }
        guard let payload = event["payload"] as? [String: Any] else { return true }
        switch event["type"] as? String {
        case "event_msg":
            if hasCompleteLine {
                observeEvent(payload)
            }
        case "turn_context":
            if let id = payload["turn_id"] as? String, !id.isEmpty {
                beginTurn(id)
            }
        case "response_item":
            let issuedAt = hasCompleteLine && payload["type"] as? String == "function_call"
                && payload["name"] as? String == CodexAsyncQuestionOccurrence.toolName
                ? CodexAsyncQuestionObservationPolicy.issuedAt(event["timestamp"] as? String) : nil
            return observeItem(payload, issuedAt: issuedAt)
        default: break
        }
        return true
    }

    private mutating func observeEvent(_ payload: [String: Any]) {
        guard let id = payload["turn_id"] as? String, !id.isEmpty else { return }
        switch payload["type"] as? String {
        case "task_started":
            guard !completedTurnIDs.contains(id) else { return }
            beginTurn(id)
            activeTurnID = id
            endedTurnID = nil
        case "item_started", "item_completed":
            // The bounded tail may begin after task_started. These are native, turn-bound
            // item events; a late item for an already ended turn must never resurrect it.
            if activeTurnID == nil, endedTurnID == nil, !completedTurnIDs.contains(id) {
                activeTurnID = id
            }
        case "task_complete", "turn_aborted":
            completeTurn(id)
        default: break
        }
    }

    private mutating func completeTurn(_ id: String) {
        guard completedTurnIDs.insert(id).inserted else { return }
        previousEndedTurnID = endedTurnID ?? pendingPredecessorID
        pendingPredecessorID = nil
        endedTurnID = id
        if activeTurnID == id {
            activeTurnID = nil
        }
        let calls = pending.filter { $0.value.activeTurnID == id }.map(\.key)
        for call in calls {
            finish(call)
        }
        if turnID == id {
            turnID = nil
        }
    }

    private mutating func beginTurn(_ id: String) {
        guard !completedTurnIDs.contains(id) else { return }
        if turnID != id {
            pendingPredecessorID = endedTurnID
            endedTurnID = nil
            previousEndedTurnID = nil
        }
        turnID = id
        // No later turn can make an earlier callback the current question.
        pending = pending.filter { $0.value.activeTurnID == id }
    }

    private mutating func observeItem(_ payload: [String: Any], issuedAt: Date?) -> Bool {
        asyncQuestions.observe(payload, originatingTurnID: turnID, issuedAt: issuedAt)
        guard let call = payload["call_id"] as? String, !call.isEmpty else { return true }
        switch payload["type"] as? String {
        case "function_call_output": finish(call)
        case "function_call":
            guard payload["name"] as? String == "request_user_input", let turnID,
                  let id = AppServerPendingQuestion.inputOccurrenceID(
                      threadID: threadID, turnID: turnID, callID: call,
                  ), validQuestions(payload), pending.count < 200, pending[call] == nil,
                  !resolved.contains(id) else {
                return payload["name"] as? String != "request_user_input"
            }
            pending[call] = .init(
                threadID: threadID, status: .waitingOnUserInput, activeTurnID: turnID,
                occurrenceID: id, capturedAt: Date(),
            )
        default: break
        }
        return true
    }

    private func validQuestions(_ payload: [String: Any]) -> Bool {
        guard let arguments = payload["arguments"] as? String,
              let data = arguments.data(using: .utf8), data.count <= 256 * 1024,
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              args["is_blocking"] as? Bool != false,
              let questions = args["questions"] as? [[String: Any]], !questions.isEmpty, questions.count <= 64
        else { return false }
        let ids = questions.compactMap { $0["id"] as? String }
        return ids.count == questions.count && Set(ids).count == ids.count
            && ids.allSatisfy { !$0.isEmpty && $0.utf8.count <= 4096 && !$0.utf8.contains(0) }
    }

    private mutating func finish(_ call: String) {
        guard let question = pending.removeValue(forKey: call) else { return }
        if !resolved.contains(question.occurrenceID) {
            resolved.append(question.occurrenceID)
        }
        if resolved.count > 200 {
            resolved.removeFirst(resolved.count - 200)
        }
    }
}
