import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    func consumeNotifications(accountID: AccountID, client: CodexAppServerClient) async {
        // Abfrageschleife: Ereignisstrom; der Timeout (10 s) ist nur eine Lebendprüfung, 1 RPC je Konto, nicht auf dem Hauptthread.
        while !Task.isCancelled {
            if let notification = await client.nextNotification(timeout: .seconds(10)) {
                guard await authorized(accountID: accountID, client: client) else {
                    _ = emit(.unavailable(accountID: accountID))
                    continue
                }
                if process(notification, accountID: accountID) {
                    await recoverSubscriberOverflow(accountID: accountID, client: client)
                }
            } else {
                guard !Task.isCancelled else { return }
                guard await authorized(accountID: accountID, client: client),
                      await transportIsResponsive(client)
                else {
                    _ = emit(.unavailable(accountID: accountID))
                    return
                }
                // A healthy transport can still lose a terminal notification while the app
                // server is under load. Reconcile the active evaluation so its waiter does
                // not remain open until the ten-minute deadline.
                try? await reconcile(accountID: accountID, client: client)
            }
            let state = await client.notificationInboxState()
            guard state.requiresResync else { continue }
            do {
                try await reconcile(accountID: accountID, client: client)
                await client.acknowledgeNotificationResync(through: state.generation)
                reportedOverflow[accountID] = nil
                pendingSubscriberResync.insert(accountID)
                let dropped = emit(.resyncRequired(accountID: accountID))
                if !dropped, !eventSubscribers.isEmpty {
                    pendingSubscriberResync.remove(accountID)
                }
            } catch {
                if reportedOverflow[accountID] != state.overflowGeneration {
                    reportedOverflow[accountID] = state.overflowGeneration
                    _ = emit(.unavailable(accountID: accountID))
                }
            }
        }
    }

    func process(_ notification: AppServerNotification, accountID: AccountID) -> Bool {
        // Requests remain unanswered: the interactive CLI owns them. Refresh the read projection
        // even when a second dialog appears without changing the turn or waiting status.
        guard let fields = notification.params?.objectValue else { return false }
        if notification.requestID != nil {
            return processQuestionRequest(notification, fields: fields, accountID: accountID)
        }
        if notification.method == "thread/started",
           let parentID = fields["thread"]?.objectValue?["parentThreadId"]?.stringValue,
           attachedContexts.keys.contains(where: { $0.accountID == accountID && $0.threadID == parentID }) {
            if let childID = fields["thread"]?.objectValue?["id"]?.stringValue {
                observedSubagentParents[.init(accountID: accountID, threadID: childID)] = parentID
            }
            return emit(.changed(accountID: accountID, threadID: parentID))
        }
        let threadID = fields["threadId"]?.stringValue
        if let threadID {
            updateCoordinatorContext(
                method: notification.method, fields: fields, accountID: accountID, threadID: threadID,
            )
            updateEvaluationState(
                method: notification.method,
                fields: fields,
                accountID: accountID,
                threadID: threadID,
            )
        }
        guard let threadID,
              Self.changeMethods.contains(notification.method),
              notification.method != "item/completed" || fields["item"].map({
                  let type = $0.objectValue?["type"]?.stringValue
                  return (type == "userMessage" || type == "agentMessage") && Self.message(from: $0) != nil
              }) == true
        else { return false }
        let parentID = observedSubagentParents[.init(accountID: accountID, threadID: threadID)]
        let selectedThreadID = parentID ?? threadID
        guard attachedContexts.keys.contains(where: {
            $0.accountID == accountID && $0.threadID == selectedThreadID
        }) else { return false }
        return emit(.changed(accountID: accountID, threadID: selectedThreadID))
    }

    func removeEventSubscriber(_ id: UUID) {
        eventSubscribers[id] = nil
        if eventSubscribers.isEmpty {
            pendingSubscriberResync.formUnion(connections.keys)
        }
    }
}

private extension CodexOrchestrationRuntime {
    func processQuestionRequest(
        _ notification: AppServerNotification, fields: [String: JSONValue], accountID: AccountID,
    ) -> Bool {
        guard Self.questionMethods.contains(notification.method),
              let threadID = fields["threadId"]?.stringValue,
              attachedContexts.keys.contains(where: {
                  $0.accountID == accountID && $0.threadID == threadID
              }) else { return false }
        return emit(.changed(accountID: accountID, threadID: threadID))
    }

    static let questionMethods: Set<String> = [
        "item/tool/requestUserInput", "item/commandExecution/requestApproval",
        "item/fileChange/requestApproval", "item/permissions/requestApproval",
    ]

    static let changeMethods: Set<String> = [
        "thread/status/changed",
        "thread/settings/updated",
        "thread/goal/updated",
        "thread/goal/cleared",
        "turn/started",
        "turn/completed",
        "item/completed",
        "serverRequest/resolved",
    ]

    func emit(_ event: OrchestrationRuntimeEvent) -> Bool {
        let hadSubscribers = !eventSubscribers.isEmpty
        var dropped = false
        var terminated: [UUID] = []
        for (id, continuation) in eventSubscribers {
            switch continuation.yield(event) {
            case .dropped: dropped = true
            case .terminated: terminated.append(id)
            case .enqueued: break
            @unknown default: dropped = true
            }
        }
        terminated.forEach { eventSubscribers[$0] = nil }
        if !hadSubscribers || dropped, case let .changed(accountID, _) = event {
            pendingSubscriberResync.insert(accountID)
        }
        return dropped
    }

    func recoverSubscriberOverflow(accountID: AccountID, client: CodexAppServerClient) async {
        pendingSubscriberResync.insert(accountID)
        do {
            try await reconcile(accountID: accountID, client: client)
            let dropped = emit(.resyncRequired(accountID: accountID))
            if !dropped, !eventSubscribers.isEmpty {
                pendingSubscriberResync.remove(accountID)
            }
        } catch {
            _ = emit(.unavailable(accountID: accountID))
        }
    }

    func transportIsResponsive(_ client: CodexAppServerClient) async -> Bool {
        do {
            _ = try await client.listModels(limit: 1, includeHidden: false)
            return true
        } catch { return false }
    }

    func authorized(accountID: AccountID, client: CodexAppServerClient) async -> Bool {
        guard let profile = try? await validatedProfile(accountID),
              let connection = connections[accountID],
              connection.profile == profile,
              connection.client === client
        else { return false }
        return true
    }

    func updateEvaluationState(
        method: String,
        fields: [String: JSONValue],
        accountID: AccountID,
        threadID: String,
    ) {
        guard evaluationThreads[accountID] == threadID else { return }
        if recordEvaluationUsage(method: method, fields: fields, threadID: threadID) {
            return
        }
        let turnID = fields["turnId"]?.stringValue
            ?? fields["turn"]?.objectValue?["id"]?.stringValue
        guard let turnID else { return }
        let key = EvaluationKey(accountID: accountID, threadID: threadID, turnID: turnID)
        if method == "item/completed", let item = fields["item"],
           let text = Self.finalAgentText(from: [item]) {
            finalTextCache[key] = text
            trimEvaluationCaches()
            return
        }
        guard method == "turn/completed", let turn = fields["turn"],
              let record = try? turn.decode(TurnRecord.self)
        else { return }
        let completion = EvaluationCompletion(
            status: Self.statusString(record.status) ?? "unknown",
            finalText: Self.finalAgentText(from: record.items) ?? finalTextCache[key],
            tokensUsed: tokenTotals[threadID], usage: tokenBreakdowns[threadID], model: evaluationModels[threadID],
            failure: turn.objectValue?["error"]?.objectValue?["codexErrorInfo"]?.stringValue
                == "contextWindowExceeded" ? .contextWindowExceeded : nil,
        )
        complete(key, with: completion)
    }

    func complete(_ key: EvaluationKey, with completion: EvaluationCompletion) {
        finalTextCache[key] = nil
        if let waiter = evaluationWaiters.removeValue(forKey: key) {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: completion)
        } else {
            completionCache[key] = completion
            trimEvaluationCaches()
        }
    }

    func trimEvaluationCaches() {
        while completionCache.count > 32, let key = completionCache.keys.first {
            completionCache[key] = nil
        }
        while finalTextCache.count > 32, let key = finalTextCache.keys.first {
            finalTextCache[key] = nil
        }
    }

    func reconcile(accountID: AccountID, client: CodexAppServerClient) async throws {
        let profile = try await validatedProfile(accountID)
        guard let connection = connections[accountID], connection.profile == profile,
              connection.client === client
        else { throw OrchestrationError.permissionChanged }
        let contexts = attachedContexts.values.filter { $0.identity.accountID == accountID }
        for context in contexts {
            guard let threadID = context.identity.threadID else { continue }
            _ = try await loadSnapshot(client: client, identity: context.identity, threadID: threadID)
        }
        guard let evaluation = currentEvaluation, evaluation.accountID == accountID else { return }
        let page = try await client.listTurns(
            threadID: evaluation.threadID,
            limit: 2,
            sortDirection: .descending,
            itemsView: .notLoaded,
        )
        guard let turn = page.data.first(where: { $0.id == evaluation.turnID }),
              let status = Self.statusString(turn.status), ["completed", "failed", "interrupted"].contains(status)
        else { return }
        let final = try await finalTextForReconcile(client: client, evaluation: evaluation, turn: turn)
        guard status != "completed" || final != nil else { return }
        complete(evaluation, with: EvaluationCompletion(
            status: status,
            finalText: final,
            tokensUsed: tokenTotals[evaluation.threadID], usage: tokenBreakdowns[evaluation.threadID],
            model: evaluationModels[evaluation.threadID],
        ))
    }
}
