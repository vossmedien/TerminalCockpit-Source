import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

extension AppServerSessionSource: CodexNativeWaitingObserving {
    public func nativeWaitingOccurrence(threadID: String) async throws -> CodexNativeWaitingOccurrence? {
        try await nativeWaitingSnapshot(threadID: threadID).pending
    }

    public func nativeWaitingSnapshot(threadID: String) async throws -> CodexNativeWaitingSnapshot {
        let native = nativeQuestionConnections[threadID]
        let client = if let native {
            native.client
        } else {
            try await appServerConnection()
        }
        let thread = try await client.readThread(id: threadID, includeTurns: false).thread
        guard thread.id == threadID else {
            throw CodexAppServerError.invalidMessage("native_waiting_thread_mismatch")
        }
        let rollout = await readQuestionRollout(thread: thread)
        let live = try await liveWaitingQuestion(client: client, thread: thread)
        let resolved = await client.resolvedQuestionOccurrenceIDs(threadID: threadID)
        let asyncLive = await native?.snapshot(threadID: threadID)
        let nativeStatus = status(thread.status)
        return .init(
            threadID: threadID, pending: live ?? rollout?.pending,
            resolvedOccurrenceIDs: Array(Set(resolved + (rollout?.resolvedOccurrenceIDs ?? []))).sorted(),
            pendingAsyncQuestions: rollout?.pendingAsyncQuestions ?? [],
            resolvedAsyncOccurrenceIDs: (asyncLive?.resolvedAsyncOccurrenceIDs ?? [])
                + (rollout?.resolvedAsyncOccurrenceIDs ?? []).filter {
                    !(asyncLive?.resolvedAsyncOccurrenceIDs.contains($0) ?? false)
                },
            observedAsyncQuestions: rollout?.observedAsyncQuestions ?? [],
            recentUserInputs: rollout?.recentUserInputs ?? [],
            liveAsyncConnectionID: asyncLive?.liveAsyncConnectionID,
            liveAsyncQuestions: asyncLive?.liveAsyncQuestions ?? [],
            liveAsyncServerRequestOccurrenceIDs: asyncLive?.liveAsyncServerRequestOccurrenceIDs ?? [],
            closedLiveAsyncOccurrenceIDs: asyncLive?.closedLiveAsyncOccurrenceIDs ?? [],
            resolvedLiveAsyncOccurrenceIDs: asyncLive?.resolvedLiveAsyncOccurrenceIDs ?? [],
            resolvedLiveAsyncReplyTexts: asyncLive?.resolvedLiveAsyncReplyTexts ?? [:],
            activeTurnID: nativeStatus == .notLoaded || nativeStatus == .unknown ? rollout?.activeTurnID : nil,
            endedTurnID: rollout?.endedTurnID,
            previousEndedTurnID: rollout?.previousEndedTurnID,
            hasTurnActivityEvidence: ["idle", "active"].contains(Self.statusString(thread.status))
                || rollout?.hasTurnActivityEvidence == true,
            nativeThreadStatus: nativeStatus,
        )
    }

    private func readQuestionRollout(thread: ThreadRecord) async -> CodexNativeWaitingSnapshot? {
        guard let path = thread.path else { return nil }
        let file = URL(fileURLWithPath: path)
        let sessions = profile.historyDirectory.appending(path: "sessions", directoryHint: .isDirectory)
        let threadID = thread.id
        let cache = questionRolloutCache
        return await Task.detached(priority: .utility) {
            try? await cache.read(file: file, sessions: sessions, threadID: threadID)
        }.value
    }

    private func liveWaitingQuestion(
        client: CodexAppServerClient, thread: ThreadRecord,
    ) async throws -> CodexNativeWaitingOccurrence? {
        guard let status = Self.waitingStatus(thread.status) else { return nil }
        // Only turn identity/status are needed; full tool history can exceed the transport frame limit.
        let page = try await client.listTurns(
            threadID: thread.id, limit: 2, sortDirection: .descending, itemsView: .notLoaded,
        )
        guard let activeTurnID = page.data.prefix(2).first(where: { Self.statusString($0.status) == "inProgress" })?.id,
              !activeTurnID.isEmpty,
              let question = await client.pendingQuestion(
                  threadID: thread.id, turnID: activeTurnID,
                  kind: status == .waitingOnApproval ? .approval : .input,
              ) else { return nil }
        return .init(
            threadID: thread.id, status: status, activeTurnID: activeTurnID,
            occurrenceID: question.occurrenceID, capturedAt: Date(),
        )
    }

    private static func waitingStatus(_ value: JSONValue) -> CodexSessionStatus? {
        let flags = value.objectValue?["activeFlags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if flags.contains("waitingOnApproval") {
            return .waitingOnApproval
        }
        if flags.contains("waitingOnUserInput") {
            return .waitingOnUserInput
        }
        return nil
    }

    private static func statusString(_ value: JSONValue) -> String? {
        value.stringValue ?? value.objectValue?["type"]?.stringValue
    }
}
