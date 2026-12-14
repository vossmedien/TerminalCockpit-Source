import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime: OrchestrationSubagentTranscriptReading {
    /// Only direct children of the attached parent thread can be read; others are refused.
    public func subagentTranscript(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> OrchestrationSubagentTranscript {
        let identity = context.identity
        guard let parentThreadID = identity.threadID, attachedContexts[identity] != nil else {
            throw OrchestrationError.notManaged
        }
        let connection = try await connection(for: identity.accountID)
        let key = ObservedSubagentKey(accountID: identity.accountID, threadID: childThreadID)
        if observedSubagentParents[key] != parentThreadID {
            let known = await loadSubagents(client: connection.client, parentThreadID: parentThreadID)
            registerObservedSubagents(known, parentThreadID: parentThreadID, accountID: identity.accountID)
            guard observedSubagentParents[key] == parentThreadID else { throw OrchestrationError.notManaged }
        }
        async let threadRead = connection.client.readThread(id: childThreadID, includeTurns: false)
        let page = try await connection.client.listTurns(
            threadID: childThreadID, limit: 8, sortDirection: .descending, itemsView: .notLoaded,
        )
        let thread = try await threadRead.thread
        let read = try await Self.readContextTurns(
            client: connection.client, threadID: childThreadID, turns: Array(page.data.reversed()),
        )
        let turns = read.turns
        let complete = page.nextCursor == nil && read.complete
        let entries = turns.flatMap { turn in
            [Self.turnEntry(turn)] + turn.items.enumerated().compactMap { index, item in
                Self.transcriptEntry(from: item, id: "\(turn.id)-\(index)")
            }
        }
        var visible = Array(entries.suffix(200))
        if !complete || entries.count > 200 {
            visible.append(.init(id: "history-coverage", kind: .progress, text: "Ältere Items nicht geladen."))
        }
        return OrchestrationSubagentTranscript(
            threadID: childThreadID,
            status: Self.statusString(thread.status) ?? "unknown",
            isTurnActive: turns.contains { Self.statusString($0.status) == "inProgress" },
            entries: visible,
        )
    }

    static func transcriptEntry(from item: JSONValue, id: String) -> OrchestrationTranscriptEntry? {
        guard let object = item.objectValue, let type = object["type"]?.stringValue else { return nil }
        switch type {
        case "userMessage":
            let text = object["content"]?.arrayValue?.compactMap { value -> String? in
                value.objectValue?["type"]?.stringValue == "text" ? value.objectValue?["text"]?.stringValue : nil
            }.joined(separator: "\n") ?? ""
            return text.isEmpty ? nil : .init(id: id, kind: .task, text: Self.clippedTranscriptText(text))
        case "agentMessage":
            guard let text = object["text"]?.stringValue, !text.isEmpty else { return nil }
            let phase = object["phase"]?.stringValue
            let kind: OrchestrationTranscriptEntry.Kind = phase == nil || phase == "final_answer" ? .message : .progress
            return .init(id: id, kind: kind, text: Self.clippedTranscriptText(text))
        case "commandExecution":
            guard let command = object["command"]?.stringValue else { return nil }
            return .init(
                id: id, kind: .command, text: String(command.prefix(600)),
                detail: commandOutput(object), isRunning: object["status"]?.stringValue == "inProgress",
                durationMs: object["durationMs"]?.integerValue, exitCode: object["exitCode"]?.integerValue,
            )
        case "reasoning":
            let summary = object["summary"]?.arrayValue?.compactMap { value in
                value.stringValue ?? value.objectValue?["text"]?.stringValue
            }.joined(separator: "\n") ?? ""
            return summary.isEmpty ? nil : .init(id: id, kind: .reasoning, text: String(summary.prefix(2000)))
        case "fileChange":
            let paths = object["changes"]?.arrayValue?.compactMap { $0.objectValue?["path"]?.stringValue } ?? []
            guard !paths.isEmpty else { return nil }
            return .init(
                id: id, kind: .fileChange, text: paths.prefix(12).joined(separator: "\n"),
                isRunning: object["status"]?.stringValue == "inProgress",
            )
        default:
            return nil
        }
    }

    static func turnEntry(_ turn: TurnRecord) -> OrchestrationTranscriptEntry {
        var duration: Int?
        if let started = turn.startedAt, let completed = turn.completedAt {
            duration = Int((completed - started) * 1000)
        }
        return .init(
            id: "\(turn.id)-turn", kind: .turn, text: "",
            isRunning: statusString(turn.status) == "inProgress",
            date: turn.startedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }, durationMs: duration,
        )
    }

    private static func clippedTranscriptText(_ text: String) -> String {
        text.count <= 8000 ? text : String(text.prefix(8000)) + " [Text gekürzt; vollständiger Text im Originalturn.]"
    }

    private static func commandOutput(_ object: [String: JSONValue]) -> String? {
        let output = object["aggregatedOutput"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.flatMap { $0.isEmpty ? nil : String($0.suffix(2000)) }
    }
}

extension CodexOrchestrationRuntime: OrchestrationSubagentInterrupting {
    /// The original parent connection is the authority. This never creates a server, resumes a
    /// thread or archives anything: a child must still be a direct, active native child.
    public func interruptSubagent(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> Bool {
        guard let parentThreadID = context.identity.threadID,
              let lease = try await existingNativeWorkConnection(
                  accountID: context.identity.accountID, threadID: parentThreadID,
              ), lease.sessionID == context.identity.sessionID,
              lease.runtimeIdentifier == context.identity.runtimeIdentifier
        else { throw OrchestrationError.notManaged }

        try await lease.validateBinding()
        // The bounded child overview is for presentation only. Its newest customer-been entries must
        // not decide whether this exact requested child still belongs to the bound parent.
        let child = try await lease.client.readThread(id: childThreadID, includeTurns: false).thread
        guard Self.isDirectSubagent(child, of: parentThreadID),
              try await lease.client.hasActiveTurn(threadID: childThreadID)
        else { return false }

        try await lease.validateBinding()
        let interrupted = try await lease.client.interruptActiveTurn(threadID: childThreadID) {
            try await lease.validateBinding()
        }
        try await lease.validateBinding()
        return interrupted
    }
}

extension CodexOrchestrationRuntime: OrchestrationTurnInterrupting {
    /// The session's own original connection, as for a child above: `turn/interrupt` on exactly the
    /// server its terminal attaches to. No server start, no resume, no archive.
    public func interruptActiveTurn(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard let threadID = context.identity.threadID,
              let lease = try await existingNativeWorkConnection(
                  accountID: context.identity.accountID, threadID: threadID,
              ), lease.sessionID == context.identity.sessionID,
              lease.runtimeIdentifier == context.identity.runtimeIdentifier
        else { throw OrchestrationError.notManaged }
        try await lease.validateBinding()
        try await authorize()
        // No check inside the write: the binding reads go through this client, and a write
        // authorization runs while `turn/interrupt` holds its serial writer. Nor one after it: the
        // interrupt has taken effect, and a late binding error must not read as "not managed".
        return try await lease.client.interruptActiveTurn(threadID: threadID)
    }
}
