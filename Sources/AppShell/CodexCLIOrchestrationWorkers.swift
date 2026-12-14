import CodexAPI
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature
import SessionFeature

/// Observes a running native CLI; its existing terminal remains the only delivery writer.
public actor CodexCLIOrchestrationWorkers {
    public static let shared = CodexCLIOrchestrationWorkers()
    typealias Sender = @Sendable (
        OrchestrationSessionIdentity, String, Bool, @escaping @Sendable () async throws -> Void,
    ) async throws -> Void

    private var contexts: [OrchestrationSessionIdentity: OrchestrationSessionContext] = [:]
    private var confirmedModels: [OrchestrationSessionIdentity: OrchestrationModelSelection] = [:]
    private var commands: SessionCommandCoordinator?
    private var sender: Sender?
    private var revisions: [OrchestrationSessionIdentity: String] = [:]
    private var subscribers: [UUID: AsyncStream<OrchestrationRuntimeEvent>.Continuation] = [:]
    private var poller: Task<Void, Never>?

    func attach(
        _ context: OrchestrationSessionContext, commands: SessionCommandCoordinator, sender: @escaping Sender,
    ) {
        contexts = contexts.filter { $0.key.sessionID != context.identity.sessionID }
        contexts[context.identity] = context
        confirmedModels = confirmedModels.filter { contexts[$0.key]?.model == $0.value }
        self.commands = commands
        self.sender = sender
    }

    public func manages(_ identity: OrchestrationSessionIdentity) -> Bool {
        contexts[identity] != nil
    }

    func retain(_ identities: Set<OrchestrationSessionIdentity>) {
        contexts = contexts.filter { identities.contains($0.key) }
        revisions = revisions.filter { contexts[$0.key] != nil }
        confirmedModels = confirmedModels.filter { contexts[$0.key] != nil }
    }

    /// An observed native model updates this attachment without changing its writer or goal.
    func synchronizeModel(
        _ selection: OrchestrationModelSelection, for expected: OrchestrationSessionContext,
    ) -> OrchestrationSessionContext? {
        let updated = expected.withModel(selection)
        guard expected.usesTerminalInput,
              contexts[expected.identity] == expected || contexts[expected.identity] == updated else { return nil }
        contexts[expected.identity] = updated
        confirmedModels[expected.identity] = selection
        return updated
    }

    /// Undo only our exact update. A newer actor attachment must never be overwritten.
    func rollbackModelUpdate(
        _ updated: OrchestrationSessionContext, restoring managed: OrchestrationSessionContext?,
    ) {
        guard contexts[updated.identity] == updated else { return }
        confirmedModels[updated.identity] = nil
        if let managed, managed.usesTerminalInput, managed.identity == updated.identity {
            contexts[updated.identity] = managed
        } else {
            contexts[updated.identity] = nil
            revisions[updated.identity] = nil
        }
    }

    public func snapshot(for context: OrchestrationSessionContext) async throws -> OrchestrationRuntimeSnapshot {
        try await readSnapshot(for: context).snapshot
    }

    public func deliver(
        _ decision: OrchestrationDecision, expected: OrchestrationRuntimeSnapshot,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        guard let context = contexts[decision.target], let sender, expected.identity == context.identity else {
            throw OrchestrationError.notManaged
        }
        let current = try await readSnapshot(for: context)
        guard contexts[context.identity] == context, current.snapshot.revision == expected.revision else {
            throw OrchestrationError.notManaged
        }
        let guardedAuthorization: @Sendable () async throws -> Void = {
            try await authorize()
            try await current.lease?.validateBinding()
            try await self.validateContext(context)
        }
        try await guardedAuthorization()
        try await sender(
            context.identity, decision.deliveredInstruction ?? decision.proposal,
            decision.actionKind == .userReply, guardedAuthorization,
        )
        return .init(turnID: "", recipient: "Codex", hasTurnID: false)
    }

    static func project(
        _ observed: CodexCLIObservation, context: OrchestrationSessionContext,
        configuredModel: OrchestrationModelSelection? = nil,
        nativeWorkLease: NativeWorkReadLease? = nil, requestedReadAt: Date = .distantPast,
    ) -> OrchestrationRuntimeSnapshot {
        let question = observed.waiting?.pending
        let lease = nativeWorkLease.flatMap { lease -> NativeWorkReadLease? in
            lease.sessionID == context.identity.sessionID && lease.accountID == context.identity.accountID
                && lease.threadID == context.identity.threadID && !lease.runtimeIdentifier.isEmpty ? lease : nil
        }
        let work = boundWork(observed.nativeWork, lease: lease, requestedReadAt: requestedReadAt)
        let status = question?.status.rawValue ?? (observed.isWorking ? "active" : nativeWorkStatus(work))
        let turnEvidence = completedTurnEvidence(observed: observed, context: context, work: work)
        let activeTurnID = activeTurnID(question: question, waiting: observed.waiting, context: context, work: work)
        let history = observed.history.visibleHistory
        let userTurn = observed.waiting?.threadID == context.identity.threadID
            ? Self.userTurn(observed, session: context.identity.sessionID) : nil
        let goalCreatedAt = observed.goal?.createdAt.map { String($0) } ?? "",
            userTurnAt = userTurn.map { String($0.at.timeIntervalSince1970) } ?? ""
        let historyFingerprint = Self.historyFingerprint(history, isWorking: observed.isWorking, question: question)
        let fingerprint: [String] = [
            context.identity.accountID.rawValue.uuidString, context.identity.sessionID.rawValue.uuidString,
            context.identity.threadID ?? "", observed.goal?.objective ?? "", observed.goal?.state.rawValue ?? "",
            status, activeTurnID ?? "", question?.occurrenceID ?? "", configuredModel?.model ?? "",
            configuredModel?.reasoningEffort ?? "",
            goalCreatedAt, userTurnAt,
            turnEvidence?.last ?? "", turnEvidence?.previous ?? "",
        ] + workFingerprint(work, lease: lease) + historyFingerprint
        let revision = SHA256.hash(data: Data(fingerprint.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
        var result = OrchestrationRuntimeSnapshot(
            identity: context.identity, revision: revision, activeTurnID: activeTurnID,
            turnListRead: work?.isWorking != nil, backgroundWork: work?.backgroundWork,
            status: status, goal: observed.goal?.objective, goalStatus: observed.goal?.state.rawValue,
            recentMessages: history.map { "\($0.role == .user ? "Nutzer" : "Codex"): \($0.text)" },
            capturedAt: work?.capturedAt ?? observed.capturedAt, goalReadStartedAt: observed.goalReadStartedAt,
            configuredModel: configuredModel,
            subagents: work?.subagents, instructionSources: context.instructionSources,
            nativeGoalCreatedAt: observed.goal?.createdAt, itemCoverageComplete: false,
        )
        (result.lastUserTurnAt, result.messagesBeforeUserTurn) = (userTurn?.at, userTurn?.messagesBefore)
        result.questionOccurrenceID = question?.occurrenceID
        result.resolvedQuestionOccurrenceIDs = observed.waiting?.resolvedOccurrenceIDs ?? []
        applyCompletedTurnEvidence(observed, work: work, completed: turnEvidence, to: &result)
        return result
    }

    public func turnResponse(for context: OrchestrationSessionContext, marker: String) async throws
        -> OrchestrationTurnResponse? {
        guard let commands, let threadID = context.identity.threadID, contexts[context.identity] == context else {
            throw OrchestrationError.notManaged
        }
        let observed = try await commands.observeCLI(accountID: context.identity.accountID, threadID: threadID)
        let messages = observed.history.visibleHistory
        guard let index = messages.lastIndex(where: { $0.role == .user && $0.text.contains(marker) }) else {
            return .init(text: nil, isComplete: false)
        }
        let response = messages.dropFirst(index + 1).last(where: { $0.role == .assistant })?.text
        return .init(
            text: response,
            isComplete: response != nil && !observed.isWorking && observed.waiting?.pending == nil,
        )
    }

    public func events() -> AsyncStream<OrchestrationRuntimeEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<OrchestrationRuntimeEvent>
            .makeStream(bufferingPolicy: .bufferingNewest(128))
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.removeSubscriber(id) } }
        if poller == nil {
            poller = Task { [weak self] in
                // Abfrageschleife: 10 s Takt auf das Rollout des laufenden Workers; Grenze: nur laufende Worker, Ablösung wäre ein vnode-Dateimonitor.
                while !Task.isCancelled {
                    await self?.pollOnce()
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
        return stream
    }

    private func pollOnce() async {
        for (identity, context) in contexts {
            guard !Task.isCancelled, let threadID = identity.threadID,
                  let snapshot = try? await snapshot(for: context),
                  revisions.updateValue(snapshot.revision, forKey: identity) != snapshot.revision else { continue }
            for continuation in subscribers.values {
                continuation.yield(.changed(accountID: identity.accountID, threadID: threadID))
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty {
            poller?.cancel()
            poller = nil
        }
    }
}

private extension CodexCLIOrchestrationWorkers {
    static func historyFingerprint(
        _ history: [CodexVisibleMessage], isWorking: Bool, question: CodexNativeWaitingOccurrence?,
    ) -> [String] {
        history.filter { !isWorking || question != nil || $0.role == .user }
            .map { "\($0.role.rawValue)|\($0.id ?? "")|\($0.text)" }
    }

    static func activeTurnID(
        question: CodexNativeWaitingOccurrence?, waiting: CodexNativeWaitingSnapshot?,
        context: OrchestrationSessionContext, work: CodexNativeWorkSnapshot?,
    ) -> String? {
        question?.activeTurnID
            ?? (waiting?.threadID == context.identity.threadID ? waiting?.activeTurnID : nil)
            ?? work?.activeTurnID
    }

    static func completedTurnEvidence(
        observed: CodexCLIObservation, context: OrchestrationSessionContext, work: CodexNativeWorkSnapshot?,
    ) -> (last: String, previous: String?)? {
        guard let waiting = observed.waiting,
              waiting.threadID == context.identity.threadID,
              waiting.hasTurnActivityEvidence,
              waiting.activeTurnID == nil,
              waiting.nativeThreadStatus != .active,
              let ended = waiting.endedTurnID, !ended.isEmpty,
              observed.isWorking == false,
              nativeWorkStatus(work) == "idle"
        else { return nil }
        return (ended, waiting.previousEndedTurnID)
    }

    static func boundWork(
        _ work: CodexNativeWorkSnapshot?, lease: NativeWorkReadLease?, requestedReadAt: Date,
    ) -> CodexNativeWorkSnapshot? {
        guard let work, let lease, work.matches(
            accountID: lease.accountID, historyAccountID: lease.historyAccountID,
            threadID: lease.threadID, runtimeIdentifier: lease.runtimeIdentifier,
        ), work.readStartedAt >= requestedReadAt, work.isFresh() else { return nil }
        // The CLI frontend identity stays separate from its validated original backend lease.
        return work
    }

    static func workFingerprint(_ work: CodexNativeWorkSnapshot?, lease: NativeWorkReadLease?) -> [String] {
        [
            work?.activeTurnID ?? "", work?.backgroundWork.map { String(describing: $0.items) } ?? "unknown-background",
            work?.subagents.map { String(describing: $0) } ?? "unknown-children",
            lease?.runtimeIdentifier ?? "unknown-backend", lease?.historyAccountID.rawValue.uuidString ?? "",
            work?.completedTurnWithoutProgress?.turnID ?? "unknown-progress",
            work?.completedTurnWithoutProgress?.previousTurnID ?? "",
            work?.completedTurnWithoutProgress?.messageID ?? "",
        ]
    }

    func readSnapshot(for context: OrchestrationSessionContext) async throws
        -> (snapshot: OrchestrationRuntimeSnapshot, lease: NativeWorkReadLease?) {
        guard contexts[context.identity] == context, let commands, let threadID = context.identity.threadID else {
            throw OrchestrationError.notManaged
        }
        let requestedReadAt = Date()
        var lease = try? await commands.nativeWorkReadLease(
            accountID: context.identity.accountID, threadID: threadID, sessionID: context.identity.sessionID,
        )
        guard contexts[context.identity] == context else { throw OrchestrationError.notManaged }
        let observed = try await commands.observeCLI(
            accountID: context.identity.accountID, threadID: threadID, nativeWorkLease: lease,
        )
        do { try await lease?.validateBinding() } catch { lease = nil }
        guard contexts[context.identity] == context else { throw OrchestrationError.notManaged }
        return (
            Self.project(
                observed, context: context, configuredModel: confirmedModels[context.identity],
                nativeWorkLease: lease, requestedReadAt: requestedReadAt,
            ), lease,
        )
    }

    func validateContext(_ context: OrchestrationSessionContext) throws {
        guard contexts[context.identity] == context else { throw OrchestrationError.notManaged }
    }

    static func nativeWorkStatus(_ work: CodexNativeWorkSnapshot?) -> String {
        guard let work else { return "unknown" }
        if work.isWorking == true || work.activeTurnID != nil ||
            work.subagents?.items.contains(where: { $0.status == "active" }) == true {
            return "active"
        }
        guard let background = work.backgroundWork, !background.isStale,
              background.capturedAt >= work.readStartedAt, background.capturedAt <= work.capturedAt else {
            return "unknown"
        }
        if background.items.contains(where: \.isRunning) {
            return "active"
        }
        guard work.isWorking == false, !background.hasMore,
              work.subagents?.hasMore == false else { return "unknown" }
        return "idle"
    }
}
