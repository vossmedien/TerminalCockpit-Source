import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation

extension AppServerSessionSource: CodexNativeWorkObserving {
    public func nativeWorkSnapshot(
        accountID _: AccountID, historyAccountID _: AccountID, threadID _: String,
    ) async throws -> CodexNativeWorkSnapshot? {
        // This source's independent history helper is not the original terminal backend.
        // Composition must supply its existing connection below; reads never launch/resume it.
        nil
    }

    /// `validateBinding` verifies the original account/history/thread/backend generation both
    /// before and after the read, without launching, loading or acquiring a thread writer.
    public func nativeWorkSnapshot(
        accountID: AccountID, historyAccountID: AccountID, threadID: String,
        connection: CodexAppServerClient, runtimeIdentifier: String,
        validateBinding: @Sendable () async throws -> Void,
    ) async throws -> CodexNativeWorkSnapshot? {
        guard account.id == accountID, !threadID.isEmpty, !runtimeIdentifier.isEmpty else { return nil }
        try await validateBinding()
        let started = Date()
        let generation = connectionGeneration
        guard await connection.initialization?.codexHome == profile.homeDirectory.path else { return nil }
        let original = try await connection.readThread(id: threadID).thread
        guard original.id == threadID else { return nil }
        let turns = try? await readNativeWorkTurns(connection, threadID: threadID)
        let children = try? await readNativeWorkChildren(connection, threadID: threadID)
        let terminals = try? await readNativeWorkTerminals(
            connection, threads: [original] + (children ?? []),
        )
        let progress = try? await readNativeWorkCompletedTurn(connection, threadID: threadID, turns: turns)
        let final = try await connection.readThread(id: threadID).thread
        let goal = try await connection.readGoal(threadID: threadID)
        guard goal == nil || goal?.threadId == threadID else { return nil }
        guard final.id == threadID, final.sessionId == original.sessionId,
              final.cwd == original.cwd, generation == connectionGeneration,
              !connectionIsStopping else { return nil }
        try await validateBinding()
        let captured = Date()
        let active = turns?.first(where: { Self.workStatus($0.status) == "inProgress" })?.id
        let working = Self.nativeWorkActivity(status: final.status, turns: turns)
        let direct = children.map { Self.nativeWorkDirectChildren($0, parent: threadID) }
        let work: SessionBackgroundWork? = if let children, let terminals {
            .init(items: children.map(Self.nativeWorkAgentItem) + terminals, capturedAt: captured)
        } else {
            nil
        }
        return .init(
            accountID: accountID, historyAccountID: historyAccountID, threadID: threadID,
            source: "Codex app-server · \(profile.homeDirectory.path) · history \(profile.historyDirectory.path)",
            readStartedAt: started, capturedAt: captured, activeTurnID: active, isWorking: working,
            subagents: direct, backgroundWork: work,
            goal: goal.flatMap(Self.nativeWorkGoal), goalWasRead: true, runtimeIdentifier: runtimeIdentifier,
            completedTurnWithoutProgress: progress?.goal == goal.flatMap(Self.nativeWorkGoal) ? progress : nil,
        )
    }

    private static func nativeWorkGoal(_ native: ThreadGoal) -> CodexThreadGoalSnapshot? {
        CodexThreadGoalState(rawValue: native.status.rawValue).map {
            .init(objective: native.objective, state: $0, tokenBudget: native.tokenBudget, createdAt: native.createdAt)
        }
    }

    private func readNativeWorkCompletedTurn(
        _ connection: CodexAppServerClient, threadID: String, turns: [TurnRecord]?,
    ) async throws -> CodexNativeCompletedTurnEvidence? {
        guard let turns, let turn = turns.first, Self.workStatus(turn.status) == "completed",
              let nativeGoal = try await connection.readGoal(threadID: threadID), nativeGoal.threadId == threadID,
              let goal = Self.nativeWorkGoal(nativeGoal), goal.state == .active,
              goal.createdAt != nil else { return nil }
        let proof = try await Self.nativeWorkCompletedTurnEvidence(turns: turns, goal: goal) { cursor in
            let page = try await connection.listThreadItems(
                threadID: threadID, turnID: turn.id, cursor: cursor, limit: 1, timeout: .seconds(3),
            )
            return (page.data, page.nextCursor)
        }
        guard let proof else { return nil }
        let confirmed = try await connection.listTurns(threadID: threadID, limit: 2, itemsView: .notLoaded)
        let currentGoal = try await connection.readGoal(threadID: threadID)
        guard Array(confirmed.data.prefix(2)) == Array(turns.prefix(2)),
              currentGoal?.threadId == threadID, currentGoal.flatMap(Self.nativeWorkGoal) == goal else { return nil }
        return proof
    }

    /// Use the existing eight-page ceiling. Incomplete, foreign and unknown items never prove no work;
    /// retain only identities, not another copy of native tool/message payloads.
    static func nativeWorkCompletedTurnEvidence(
        turns: [TurnRecord], goal: CodexThreadGoalSnapshot,
        read: @Sendable (String?) async throws -> (items: [ThreadItemEntry], next: String?),
    ) async throws -> CodexNativeCompletedTurnEvidence? {
        guard goal.state == .active, goal.createdAt != nil,
              let turn = turns.first, !turn.id.isEmpty, workStatus(turn.status) == "completed",
              Set(turns.map(\.id)).count == turns.count else { return nil }
        let items = try await nativeWorkPages { cursor in
            let page = try await read(cursor)
            let identities = page.items.map { entry in
                (entry.turnId, entry.item.objectValue?["id"]?.stringValue, entry.item.objectValue?["type"]?.stringValue)
            }
            return (identities, page.next)
        }
        var seen = Set<String>(), message: String?
        for (sourceTurn, itemID, itemType) in items {
            guard sourceTurn == turn.id, let id = itemID, !id.isEmpty, seen.insert(id).inserted, let type = itemType,
                  ["userMessage", "agentMessage", "reasoning"].contains(type) else { return nil }
            if type == "agentMessage" {
                message = id
            }
        }
        guard let message else { return nil }
        return .init(turnID: turn.id, previousTurnID: turns.dropFirst().first?.id, messageID: message, goal: goal)
    }

    private static func nativeWorkDirectChildren(_ records: [ThreadRecord], parent: String)
        -> OrchestrationSubagentCollection {
        .init(items: records.filter { $0.parentThreadId == parent }.map(nativeWorkChild), hasMore: false)
    }

    /// Bound work per read. Larger/repeating cursor chains stay unknown; never truncate to empty.
    static func nativeWorkPages<Item: Sendable>(
        _ read: @Sendable (String?) async throws -> (items: [Item], next: String?),
    ) async throws -> [Item] {
        var cursor: String?
        var visited = Set<String>()
        var items: [Item] = []
        for _ in 0 ..< 8 {
            try Task.checkCancellation()
            let page = try await read(cursor)
            items += page.items
            guard let next = page.next else { return items }
            guard !next.isEmpty, visited.insert(next).inserted else {
                throw CodexAppServerError.invalidMessage("native_work_cursor_cycle")
            }
            cursor = next
        }
        throw CodexAppServerError.invalidMessage("native_work_pagination_incomplete")
    }

    private func readNativeWorkTurns(_ connection: CodexAppServerClient, threadID: String)
        async throws -> [TurnRecord] {
        try await Self.nativeWorkPages { cursor in
            let page = try await connection.listTurns(
                threadID: threadID, cursor: cursor, limit: 100, itemsView: .notLoaded, timeout: .seconds(3),
            )
            return (page.data, page.nextCursor)
        }
    }

    private func readNativeWorkChildren(_ connection: CodexAppServerClient, threadID: String)
        async throws -> [ThreadRecord] {
        var records: [ThreadRecord] = []
        for archived in [false, true] {
            records += try await Self.nativeWorkPages { cursor in
                let page = try await connection.request(
                    method: "thread/list", params: ThreadListParams(
                        cursor: cursor, limit: 100, ancestorThreadId: threadID,
                        sourceKinds: ThreadListParams.allSourceKinds, archived: archived, useStateDbOnly: true,
                    ), as: ThreadListResult.self, timeout: .seconds(3),
                )
                return (page.data, page.nextCursor)
            }
        }
        guard Self.nativeWorkDescendantsAreBound(records, to: threadID) else {
            throw CodexAppServerError.invalidMessage("native_work_child_binding_mismatch")
        }
        // Catalog runtime status is reread individually; state DB metadata alone is not liveness.
        var refreshed: [ThreadRecord] = []
        for record in records {
            let live = try await connection.readThread(id: record.id).thread
            guard live.id == record.id, live.parentThreadId == record.parentThreadId else {
                throw CodexAppServerError.invalidMessage("native_work_child_read_mismatch")
            }
            refreshed.append(live)
        }
        return refreshed
    }

    static func nativeWorkDescendantsAreBound(_ records: [ThreadRecord], to root: String) -> Bool {
        guard Set(records.map(\.id)).count == records.count, !records.contains(where: { $0.id == root })
        else { return false }
        let parents = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.parentThreadId) })
        return records.allSatisfy { record in
            var next = record.parentThreadId
            var visited = Set([record.id])
            while let id = next, id != root {
                guard visited.insert(id).inserted, let parent = parents[id] else { return false }
                next = parent
            }
            return next == root
        }
    }

    private func readNativeWorkTerminals(_ connection: CodexAppServerClient, threads: [ThreadRecord])
        async throws -> [SessionBackgroundWork.Item] {
        var items: [SessionBackgroundWork.Item] = []
        for thread in threads {
            guard ["active", "idle"].contains(Self.workStatus(thread.status) ?? "") else {
                throw CodexAppServerError.invalidMessage("native_work_thread_not_loaded")
            }
            let terminals: [ThreadBackgroundTerminal] = try await Self.nativeWorkPages { cursor in
                let page = try await connection.request(
                    method: "thread/backgroundTerminals/list",
                    params: ThreadBackgroundTerminalsListParams(threadId: thread.id, cursor: cursor),
                    as: ThreadBackgroundTerminalsListResult.self, timeout: .seconds(3),
                )
                return (page.data, page.nextCursor)
            }
            items += terminals.map { .init(
                id: "\(thread.id)/\($0.processId)", kind: .shell, label: $0.command,
                state: .running, parentID: thread.id, command: $0.command,
            ) }
        }
        return items
    }

    static func nativeWorkActivity(status: JSONValue, turns: [TurnRecord]?) -> Bool? {
        guard let turns, turns.allSatisfy({
            ["inProgress", "completed", "interrupted", "failed"].contains(Self.workStatus($0.status) ?? "")
        }) else { return nil }
        if Self.workStatus(status) == "active" || turns.contains(where: {
            Self.workStatus($0.status) == "inProgress"
        }) {
            return true
        }
        return Self.workStatus(status) == "idle" ? false : nil
    }

    static func workStatus(_ value: JSONValue) -> String? {
        value.stringValue ?? value.objectValue?["type"]?.stringValue
    }

    private static func nativeWorkChild(_ record: ThreadRecord) -> OrchestrationSubagentSnapshot {
        .init(
            threadID: record.id, status: workStatus(record.status) ?? "unknown", name: record.name,
            preview: nil, model: record.model, reasoningEffort: record.reasoningEffort,
            updatedAt: Date(timeIntervalSince1970: TimeInterval(record.updatedAt)),
            nickname: record.agentNickname, role: record.agentRole,
        )
    }

    private static func nativeWorkAgentItem(_ record: ThreadRecord) -> SessionBackgroundWork.Item {
        .init(
            id: record.id, kind: .subagent, label: record.agentNickname ?? record.name ?? record.id,
            lastEventAt: Date(timeIntervalSince1970: TimeInterval(record.updatedAt)),
            state: workStatus(record.status) == "active" ? .running : .idle,
            parentID: record.parentThreadId, role: record.agentRole, model: record.model,
        )
    }
}
