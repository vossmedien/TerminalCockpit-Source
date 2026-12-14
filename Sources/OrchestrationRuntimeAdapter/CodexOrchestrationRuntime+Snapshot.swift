import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature

struct LoadedOrchestrationSnapshot: Sendable {
    let thread: ThreadRecord
    let goal: ThreadGoal?
    let goalReadStartedAt: Date
    let turns: [TurnRecord]
    let itemCoverageComplete: Bool
    let activeTurnID: String?
    let status: String
    let messages: [String]
    let subagents: OrchestrationSubagentCollection?
    let revision: String
}

extension CodexOrchestrationRuntime {
    public func snapshot(
        for context: OrchestrationSessionContext,
    ) async throws -> OrchestrationRuntimeSnapshot {
        let identity = context.identity
        guard let threadID = identity.threadID,
              let attached = attachedContexts[identity],
              attached.identity == identity,
              canonical(attached.workingDirectory.path) == canonical(context.workingDirectory.path)
        else { throw OrchestrationError.notManaged }
        let connection = try await connection(for: identity.accountID)
        guard identity.runtimeIdentifier == connection.endpoint.runtimeIdentifier else {
            throw OrchestrationError.permissionChanged
        }
        let loaded = try await loadSnapshot(
            client: connection.client,
            identity: identity,
            threadID: threadID,
        )
        var snapshot = OrchestrationRuntimeSnapshot(
            identity: identity,
            revision: loaded.revision,
            activeTurnID: loaded.activeTurnID,
            turnListRead: true,
            status: loaded.status,
            goal: loaded.goal?.objective,
            goalStatus: loaded.goal?.status.rawValue,
            recentMessages: loaded.messages,
            capturedAt: Date(), goalReadStartedAt: loaded.goalReadStartedAt,
            configuredModel: loaded.thread.model.map {
                .init(model: $0, reasoningEffort: loaded.thread.reasoningEffort)
            },
            configuredProvider: loaded.thread.modelProvider.isEmpty ? nil : loaded.thread.modelProvider,
            subagents: loaded.subagents,
            instructionSources: context.instructionSources,
            nativeGoalUsage: loaded.goal.map {
                .init(tokenBudget: $0.tokenBudget, tokensUsed: $0.tokensUsed, timeUsedSeconds: $0.timeUsedSeconds)
            },
            nativeGoalCreatedAt: loaded.goal?.createdAt, itemCoverageComplete: loaded.itemCoverageComplete,
        )
        await applyTurnEvidence(to: &snapshot, loaded: loaded, client: connection.client)
        await applyNativeQuestionEvidence(to: &snapshot, client: connection.client, loaded: loaded)
        return snapshot
    }

    func loadSnapshot(
        client: CodexAppServerClient,
        identity: OrchestrationSessionIdentity,
        threadID: String,
    ) async throws -> LoadedOrchestrationSnapshot {
        async let threadRead = client.readThread(id: threadID, includeTurns: false)
        let goalReadStartedAt = Date()
        async let goalRead = client.readGoal(threadID: threadID)
        async let turnRead = client.listTurns(
            threadID: threadID,
            limit: 2,
            sortDirection: .descending,
            itemsView: .notLoaded,
        )
        async let subagentsRead = loadSubagents(client: client, parentThreadID: threadID)
        let (threadResult, goal, page) = try await (threadRead, goalRead, turnRead)
        let subagents = await subagentsRead
        guard threadResult.thread.id == threadID else { throw OrchestrationError.notManaged }
        registerObservedSubagents(subagents, parentThreadID: threadID, accountID: identity.accountID)
        let read = try await Self.readContextTurns(
            client: client, threadID: threadID, turns: Array(page.data.prefix(2)), includesOldest: true,
        )
        let turns = read.turns, complete = read.complete
        var messages = Self.messages(from: turns, maximumItems: 50)
        if !complete {
            messages
                .insert(
                    "History coverage: original instruction/current output only; intervening items unknown.", at: 0,
                )
        }
        let revision = try Self.snapshotRevision(
            identity: identity, thread: threadResult.thread, goal: goal, turns: turns,
        )
        return LoadedOrchestrationSnapshot(
            thread: threadResult.thread,
            goal: goal,
            goalReadStartedAt: goalReadStartedAt,
            turns: turns,
            itemCoverageComplete: complete,
            activeTurnID: turns.first { Self.statusString($0.status) == "inProgress" }?.id,
            status: Self.threadStatusString(threadResult.thread.status) ?? "unknown",
            messages: messages,
            subagents: subagents,
            revision: revision,
        )
    }
}

extension CodexOrchestrationRuntime {
    struct SnapshotFingerprint: Encodable {
        struct Goal: Encodable {
            let objective: String
            let status: ThreadGoalStatus
            let tokenBudget: Int64?
            let createdAt: Int64
        }

        let accountID: AccountID
        let projectID: ProjectID
        let sessionID: SessionID
        let threadID: String
        let goal: Goal?
        let completedTurnID: String?
        let messages: [String]
        let configuredModel: String?
        let reasoningEffort: String?
        let configuredProvider: String
    }

    static func snapshotRevision(
        identity: OrchestrationSessionIdentity,
        thread: ThreadRecord,
        goal: ThreadGoal?,
        turns: [TurnRecord],
    ) throws -> String {
        // Tool output and child status can change many times during one native
        // Goal turn. Keep those details fresh in the UI, but ask the coordinator
        // model again only after a completed turn or a durable goal/model change.
        let completedTurn = turns.first { statusString($0.status) == "completed" }
        let payload = SnapshotFingerprint(
            accountID: identity.accountID,
            projectID: identity.projectID,
            sessionID: identity.sessionID,
            threadID: thread.id,
            goal: goal.map {
                .init(
                    objective: $0.objective, status: $0.status,
                    tokenBudget: $0.tokenBudget, createdAt: $0.createdAt,
                )
            },
            completedTurnID: completedTurn?.id,
            messages: completedTurn.map { self.messages(from: [$0], maximumItems: 50) } ?? [],
            configuredModel: thread.model,
            reasoningEffort: thread.reasoningEffort,
            configuredProvider: thread.modelProvider,
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try SHA256.hash(data: encoder.encode(payload)).map { String(format: "%02x", $0) }.joined()
    }

    /// Codex reports waiting as `active` with `activeFlags`; the flags are what matter here.
    static func threadStatusString(_ value: JSONValue) -> String? {
        let flags = value.objectValue?["activeFlags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if flags.contains("waitingOnApproval") {
            return "waitingOnApproval"
        }
        if flags.contains("waitingOnUserInput") {
            return "waitingOnUserInput"
        }
        return statusString(value)
    }

    static func statusString(_ value: JSONValue) -> String? {
        value.stringValue ?? value.objectValue?["type"]?.stringValue
    }

    static func message(from item: JSONValue) -> String? {
        guard let object = item.objectValue, let type = object["type"]?.stringValue else { return nil }
        switch type {
        case "userMessage":
            let texts = object["content"]?.arrayValue?.compactMap { value -> String? in
                guard value.objectValue?["type"]?.stringValue == "text" else { return nil }
                return value.objectValue?["text"]?.stringValue
            } ?? []
            guard !texts.isEmpty else { return nil }
            return "User: " + texts.joined(separator: "\n")
        case "agentMessage":
            let phase = object["phase"]?.stringValue
            guard phase == nil || phase == "final_answer", let text = object["text"]?.stringValue else {
                return nil
            }
            return "Codex: " + text
        case "commandExecution":
            return commandEvidence(object)
        case "fileChange":
            return fileChangeEvidence(object)
        default:
            return nil
        }
    }

    static func commandEvidence(_ object: [String: JSONValue]) -> String? {
        guard let command = object["command"]?.stringValue,
              let status = object["status"]?.stringValue
        else { return nil }
        var fields = [
            "command=\(String(command.prefix(400)))",
            "status=\(status)",
        ]
        if let cwd = object["cwd"]?.stringValue {
            fields.append("cwd=\(String(cwd.prefix(240)))")
        }
        if let exitCode = object["exitCode"]?.integerValue {
            fields.append("exitCode=\(exitCode)")
        }
        if let output = object["aggregatedOutput"]?.stringValue,
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fields.append("outputTail=\(String(output.suffix(800)))")
        }
        return "Tool commandExecution: " + fields.joined(separator: "; ")
    }

    static func fileChangeEvidence(_ object: [String: JSONValue]) -> String? {
        guard let status = object["status"]?.stringValue,
              let changes = object["changes"]?.arrayValue
        else { return nil }
        let selected = changes.prefix(12).compactMap { value -> String? in
            guard let change = value.objectValue,
                  let path = change["path"]?.stringValue
            else { return nil }
            let kind = change["kind"]?.stringValue
                ?? change["kind"]?.objectValue?["type"]?.stringValue
                ?? "unknown"
            var text = "\(kind) \(String(path.prefix(500)))"
            if let moved = change["kind"]?.objectValue?["move_path"]?.stringValue {
                text += " -> \(String(moved.prefix(500)))"
            }
            return text
        }
        guard !selected.isEmpty else { return nil }
        let omitted = max(0, changes.count - selected.count)
        let suffix = omitted > 0 ? "; +\(omitted) weitere" : ""
        return "Tool fileChange: status=\(status); " + selected.joined(separator: "; ") + suffix
    }

    static func finalAgentText(from items: [JSONValue]) -> String? {
        items.reversed().compactMap { item -> String? in
            guard let object = item.objectValue,
                  object["type"]?.stringValue == "agentMessage",
                  object["phase"]?.stringValue.map({ $0 == "final_answer" }) ?? true
            else { return nil }
            return object["text"]?.stringValue
        }.first
    }

    private func applyTurnEvidence(
        to snapshot: inout OrchestrationRuntimeSnapshot, loaded: LoadedOrchestrationSnapshot,
        client: CodexAppServerClient,
    ) async {
        snapshot.previousTurnID = loaded.turns.dropFirst().first?.id
        snapshot.latestCompletedTurnID = Self.latestCompletedTurnID(loaded.turns)
        snapshot.lastCompletedTurnID = Self.lastCompletedTurnID(
            loaded.turns, coverageComplete: loaded.itemCoverageComplete,
        )
        let turn = loaded.itemCoverageComplete
            ? Self.userTurn(in: loaded.turns, session: snapshot.identity.sessionID) : nil
        (snapshot.lastUserTurnAt, snapshot.messagesBeforeUserTurn) = (turn?.at, turn?.messagesBefore)
        guard snapshot.lastCompletedTurnID == nil, snapshot.goalStatus == "active", loaded.activeTurnID == nil,
              OrchestrationGoalLoop.hasWaitingReply(loaded.messages), let turn = loaded.turns.first,
              Self.statusString(turn.status) == "completed", let thread = snapshot.identity.threadID else { return }
        // Read at most eight full item frames; longer/unavailable waiting turns stay unknown (no pause).
        guard let proof = await Self.readGoalLoopTurn(client: client, threadID: thread, turn: turn) else { return }
        snapshot.lastCompletedTurnID = proof.id
        if let user = Self.userTurn(in: [proof], session: snapshot.identity.sessionID) {
            snapshot.lastUserTurnAt = user.at
        }
    }

    static func readGoalLoopTurn(
        client: CodexAppServerClient, threadID: String, turn: TurnRecord,
    ) async -> TurnRecord? {
        guard let proof = try? await readItems(client: client, threadID: threadID, turn: turn, maximumPages: 8),
              lastCompletedTurnID([proof.turn], coverageComplete: proof.complete) != nil else { return nil }
        return proof.turn
    }

    static func lastCompletedTurnID(_ turns: [TurnRecord], coverageComplete: Bool = true) -> String? {
        guard coverageComplete, let latest = turns.first, statusString(latest.status) == "completed" else { return nil }
        guard latest.items.allSatisfy({
            ["userMessage", "agentMessage", "reasoning"].contains($0.objectValue?["type"]?.stringValue ?? "")
        }) else { return nil } // Tools and unknown item kinds never prove lack of progress.
        return latest.id
    }
}
