import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation
import OSLog

/// Observes one native runtime generation. Disconnect discards positive authority; reconnect
/// cannot recreate pending questions from history. The Inbox retains earlier information.
actor NativeQuestionConnection {
    private static let log = Logger(
        subsystem: "de.exampleorg.TerminalCockpit", category: "codex-native-questions",
    )
    private struct LiveServerRequest {
        let occurrenceIDs: Set<String>
        /// Retained only while the original request is open, to keep its native answer identity
        /// separate from the display occurrence and from any rollout-derived call/index.
        let questionIDs: Set<String>
    }

    typealias LiveApprovalRequest = (
        notification: AppServerNotification, approval: CodexNativePendingApproval, requestedPermissions: JSONValue?,
    )

    let client: CodexAppServerClient
    let runtimeIdentifier: String
    let connectionID = UUID().uuidString
    var projection: NativeAsyncQuestionProjection?
    /// A server request's JSON-RPC ID is valid only for this connection generation.
    private var liveServerRequests: [JSONRPCRequestID: LiveServerRequest] = [:]
    var liveApprovalRequests: [JSONRPCRequestID: LiveApprovalRequest] = [:]
    var attemptedApprovals = Set<String>()
    var approvalWaiters: [JSONRPCRequestID: [CheckedContinuation<Void, Never>]] = [:]
    private var events: Task<Void, Never>?
    private var attemptedReplies = Set<String>()
    private var subscribers: [UUID: AsyncStream<CodexNativeWaitingSnapshot>.Continuation] = [:]

    init(client: CodexAppServerClient, runtimeIdentifier: String) {
        self.client = client
        self.runtimeIdentifier = runtimeIdentifier
    }

    func bind(threadID: String) {
        guard projection == nil else { return }
        projection = NativeAsyncQuestionProjection(threadID: threadID)
        events = Task { [weak self, client] in
            // Abfrageschleife: Ereignisstrom; der Timeout (30 s) ist nur eine Lebendprüfung, 1 RPC je Konto, nicht auf dem Hauptthread.
            while !Task.isCancelled, await !client.isTerminal {
                if let notification = await client.nextNotification(timeout: .seconds(30)) {
                    guard await !(client.notificationInboxState()).requiresResync else {
                        await self?.stop()
                        return
                    }
                    await self?.observe(notification)
                }
            }
            await self?.finishSubscribers()
        }
    }

    func stop() async {
        events?.cancel()
        events = nil
        liveServerRequests.removeAll()
        liveApprovalRequests.removeAll()
        Array(approvalWaiters.keys).forEach(resumeApprovalWaiters(for:))
        finishSubscribers()
        _ = await client.stop()
    }

    func snapshot(threadID: String) async -> CodexNativeWaitingSnapshot {
        guard await !client.isTerminal, await !(client.notificationInboxState()).requiresResync else {
            return .init(threadID: threadID, pending: nil)
        }
        return currentSnapshot(threadID: threadID)
    }

    private func currentSnapshot(threadID: String) -> CodexNativeWaitingSnapshot {
        guard let projection, projection.threadID == threadID, projection.isComplete else {
            return .init(threadID: threadID, pending: nil)
        }
        return .init(
            threadID: threadID, pending: nil, resolvedAsyncOccurrenceIDs: projection.resolvedOccurrenceIDs,
            liveAsyncConnectionID: connectionID, liveAsyncQuestions: projection.pendingQuestions,
            liveAsyncServerRequestOccurrenceIDs: liveServerRequests.values.flatMap(\.occurrenceIDs),
            closedLiveAsyncOccurrenceIDs: projection.closedOccurrenceIDs,
            resolvedLiveAsyncOccurrenceIDs: projection.resolvedOccurrenceIDs,
            resolvedLiveAsyncReplyTexts: projection.resolvedReplies,
            liveApprovals: sortedLiveApprovals,
        )
    }

    func questionEvents(threadID: String) async -> AsyncStream<CodexNativeWaitingSnapshot>? {
        guard await !client.isTerminal, projection?.threadID == threadID else { return nil }
        let id = UUID()
        // Overflow ends this observer instead of silently dropping a question's closure.
        let pair = AsyncStream<CodexNativeWaitingSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(200))
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        subscribers[id] = pair.continuation
        pair.continuation.yield(currentSnapshot(threadID: threadID))
        return pair.stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func finishSubscribers() {
        subscribers.values.forEach { $0.finish() }
        subscribers.removeAll()
    }

    func answer(
        occurrenceID: String, expectedConnectionID: String, answer: String,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard await !client.isTerminal, await !(client.notificationInboxState()).requiresResync else {
            throw CodexAppServerError.invalidMessage("async_question_connection_unavailable")
        }
        guard expectedConnectionID == connectionID, let projection, projection.isComplete,
              let occurrence = projection.pendingQuestions.first(where: { $0.occurrenceID == occurrenceID }),
              !attemptedReplies.contains(occurrenceID), let text = occurrence.replyText(answer: answer) else {
            throw CodexAppServerError.invalidMessage("async_question_changed")
        }
        guard !liveServerRequests.values.contains(where: { $0.occurrenceIDs.contains(occurrenceID) }) else {
            // This path owns only the notification. A server request needs its exact native
            // response contract, so it must never be converted into a turn/steer reply.
            throw CodexAppServerError.invalidMessage("async_question_server_response_unavailable")
        }
        // Intent is already durable at the caller. An uncertain RPC is never sent again.
        attemptedReplies.insert(occurrenceID)
        // Codex takes the reply "as a new user message" (#166): into the turn running now, whichever asked,
        // or as the next turn when none runs. Chosen once before sending; a refused steer never becomes a start.
        let replyTurn = projection.replyTurn
        let gate: @Sendable () async throws -> Void = { [weak self] in
            try await authorize()
            // The authorization hops actors; a turn that ended or began meanwhile is never steered or started.
            guard await self?.isPending(occurrenceID, connectionID: expectedConnectionID) == true,
                  await self?.projection?.replyTurn == replyTurn else {
                throw CodexAppServerError.invalidMessage("async_question_changed")
            }
        }
        try await send(text, threadID: occurrence.threadID, into: replyTurn, authorize: gate)
        // The RPC response can arrive before or after item/completed. Wait on the existing
        // native notification inbox, then verify the committed exact text and question identity.
        if self.projection?.resolvedReplies[occurrenceID] != text {
            if let receipt = await client.nextNotification(
                method: "item/completed", containing: text, timeout: .seconds(15),
            ) {
                observe(receipt)
            }
        }
        return self.projection?.resolvedReplies[occurrenceID] == text
    }

    private func isPending(_ occurrenceID: String, connectionID: String) async -> Bool {
        guard await !client.isTerminal, await !(client.notificationInboxState()).requiresResync else { return false }
        return self.connectionID == connectionID && projection?.isComplete == true
            && projection?.pendingQuestions.contains(where: { $0.occurrenceID == occurrenceID }) == true
    }

    private func observe(_ notification: AppServerNotification) {
        guard Self.observedMethods.contains(notification.method),
              let params = notification.params, let data = try? JSONEncoder().encode(params),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let prevQ = projection?.pendingQuestions
        let prevR = projection?.resolvedOccurrenceIDs
        let prevC = projection?.closedOccurrenceIDs
        let prevA = sortedLiveApprovals
        applyNotification(notification, object: object)
        guard let projection,
              prevQ != projection.pendingQuestions || prevR != projection.resolvedOccurrenceIDs
              || prevC != projection.closedOccurrenceIDs || prevA != sortedLiveApprovals else { return }
        Self.logEvent(
            method: notification.method, itemKind: Self.itemKind(object), threadID: projection.threadID,
            connectionID: connectionID, liveAsyncCount: projection.pendingQuestions.count,
        )
        let snapshot = currentSnapshot(threadID: projection.threadID)
        for (id, continuation) in subscribers {
            if case .dropped = continuation.yield(snapshot) {
                continuation.finish()
                subscribers[id] = nil
            }
        }
    }

    private func applyNotification(_ notification: AppServerNotification, object: [String: Any]) {
        if notification.method == "item/tool/requestUserInput", let requestID = notification.requestID,
           let request = projection?.observeLiveServerRequest(params: object) {
            liveServerRequests[requestID] = .init(
                occurrenceIDs: Set(request.occurrences.map(\.occurrenceID)), questionIDs: request.questionIDs,
            )
        } else if Self.approvalMethods.contains(notification.method), let requestID = notification.requestID,
                  let live = parseApproval(notification) {
            liveApprovalRequests[requestID] = live
        } else if notification.method == "serverRequest/resolved",
                  object["threadId"] as? String == projection?.threadID,
                  let requestID = try? notification.params?.objectValue?["requestId"]?.decode(JSONRPCRequestID.self) {
            if let request = liveServerRequests.removeValue(forKey: requestID) {
                projection?.closeLiveOccurrences(request.occurrenceIDs)
            }
            if liveApprovalRequests.removeValue(forKey: requestID) != nil {
                resumeApprovalWaiters(for: requestID)
            }
        } else {
            projection?.observeLive(method: notification.method, params: object)
            clearApprovalsOnLifecycle(notification, object: object)
        }
        if let pending = projection?.pendingQuestions.map(\.occurrenceID) {
            let stillPending = Set(pending)
            liveServerRequests = liveServerRequests.compactMapValues { request in
                let remaining = request.occurrenceIDs.intersection(stillPending)
                return remaining.isEmpty ? nil : .init(occurrenceIDs: remaining, questionIDs: request.questionIDs)
            }
        }
        if notification.method == "turn/started" {
            attemptedReplies = attemptedReplies
                .intersection(Set(projection?.pendingQuestions.map(\.occurrenceID) ?? []))
            attemptedApprovals = attemptedApprovals
                .intersection(Set(liveApprovalRequests.values.map(\.approval.occurrenceID)))
        }
    }

    private static func itemKind(_ object: [String: Any]) -> String {
        (object["item"] as? [String: Any])?["type"] as? String ?? "serverRequest"
    }

    private static func logEvent(
        method: String, itemKind: String, threadID: String, connectionID: String, liveAsyncCount: Int,
    ) {
        let event = [
            "native-question event", "method \(method)", "item \(itemKind)", "connection \(connectionID)",
            "liveAsyncCount \(liveAsyncCount)",
        ].joined(separator: " ")
        log.notice("\(event, privacy: .public) thread \(threadID, privacy: .private(mask: .hash))")
    }
}

extension NativeQuestionConnection {
    /// One reply into the turn chosen before the authorization; never a second way after a refusal.
    private func send(
        _ text: String, threadID: String, into replyTurn: NativeAsyncQuestionProjection.ReplyTurn,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        switch replyTurn {
        case let .steer(turnID):
            let result = try await client.steerTurn(
                threadID: threadID, expectedTurnID: turnID, text: text, authorize: authorize,
            )
            guard result.turnId == turnID else {
                throw CodexAppServerError.invalidMessage("async_question_turn_mismatch")
            }
        case .start:
            _ = try await client.startTurn(
                TurnStartParams(threadId: threadID, input: [TextUserInput(text: text)]), authorize: authorize,
            )
        }
    }

    var sortedLiveApprovals: [CodexNativePendingApproval] {
        liveApprovalRequests.values.map(\.approval).sorted { $0.occurrenceID < $1.occurrenceID }
    }

    /// Replies to one live Codex approval request over the app-server protocol, zero keystrokes (TC#270).
    func answerApproval(
        occurrenceID: String, expectedConnectionID: String, allow: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard await !client.isTerminal, await !(client.notificationInboxState()).requiresResync else {
            throw CodexAppServerError.invalidMessage("approval_connection_unavailable")
        }
        guard expectedConnectionID == connectionID,
              let entry = liveApprovalRequests.first(where: { $0.value.approval.occurrenceID == occurrenceID }),
              !attemptedApprovals.contains(occurrenceID) else {
            throw CodexAppServerError.invalidMessage("approval_changed")
        }
        // Claimed across the awaits so no second answer races this one; released when nothing was sent.
        attemptedApprovals.insert(occurrenceID)
        var sent = false
        defer {
            if !sent {
                attemptedApprovals.remove(occurrenceID)
            }
        }
        try await authorize()
        guard await !client.isTerminal, await !(client.notificationInboxState()).requiresResync,
              let current = liveApprovalRequests[entry.key], current.approval.occurrenceID == occurrenceID else {
            throw CodexAppServerError.invalidMessage("approval_changed")
        }
        sent = true
        try await client.reply(to: current.notification, result: Self.approvalResult(for: current, allow: allow))
        await waitForApprovalResolution(requestID: entry.key, timeout: .seconds(15))
        return liveApprovalRequests[entry.key] == nil
    }

    func resumeApprovalWaiters(for requestID: JSONRPCRequestID) {
        approvalWaiters.removeValue(forKey: requestID)?.forEach { $0.resume() }
    }
}
