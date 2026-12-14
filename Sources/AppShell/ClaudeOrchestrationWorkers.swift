import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature

/// Supervised Claude Code sessions. Claude has no app-server: the state comes from its transcript
/// file, and the Cockpit's messages are typed into the session's terminal like the user would.
public actor ClaudeOrchestrationWorkers {
    public static let shared = ClaudeOrchestrationWorkers()

    /// Session, text, user-reply flag, and the decision identity retained across delivery retries.
    public typealias Sender = @Sendable (SessionID, String, Bool, UUID) async throws -> Void
    /// Resumes a Claude tile on the model the coordinator chose, keeping its conversation.
    /// Returns whether it switched; a tile with background work keeps its process and model.
    public typealias ModelSwitcher = @Sendable (SessionID, OrchestrationModelSelection) async throws -> Bool

    private var contexts: [OrchestrationSessionIdentity: OrchestrationSessionContext] = [:]
    private var configurationDirectories: [AccountID: URL] = [:]
    private var revisions: [OrchestrationSessionIdentity: String] = [:]
    /// The parsed transcript of each supervised session until its file grows. 37 sessions' 1.5-MB
    /// tails exceeded the shared `ReadCache` budget, so its LRU evicted every entry before the next
    /// read and each status refresh re-parsed unchanged files (1697: ~5 % app CPU at rest).
    /// Bounded to the most recently read sessions; `contexts` keeps closed workers' identities.
    private var parsed: [OrchestrationSessionIdentity: (stamp: String, transcript: ClaudeTranscript, use: UInt64)] = [:]
    private var parsedClock: UInt64 = 0
    static let parsedLimit = 64
    private var sender: Sender?
    private var modelSwitcher: ModelSwitcher?
    /// A switch resumes the tile and reads its whole conversation again without cache, so a tile
    /// changes model at most once an hour; in between the step runs on the current model.
    static let modelSwitchInterval: TimeInterval = 60 * 60
    private var lastModelSwitch: [SessionID: Date] = [:]
    private var subscribers: [UUID: AsyncStream<OrchestrationRuntimeEvent>.Continuation] = [:]
    private var poller: Task<Void, Never>?

    public func setSender(_ sender: @escaping Sender) {
        self.sender = sender
    }

    public func setModelSwitcher(_ switcher: @escaping ModelSwitcher) {
        modelSwitcher = switcher
    }

    func attach(_ context: OrchestrationSessionContext, configurationDirectory: URL?) {
        contexts = contexts.filter { $0.key.sessionID != context.identity.sessionID }
        contexts[context.identity] = context
        configurationDirectories[context.identity.accountID] = configurationDirectory
        startPolling()
    }

    public func manages(_ identity: OrchestrationSessionIdentity) -> Bool {
        contexts[identity] != nil
    }

    public func snapshot(for context: OrchestrationSessionContext) throws -> OrchestrationRuntimeSnapshot {
        let transcript = try read(context)
        // A goal the Cockpit paused because the session only waited: the coordinator reads that
        // the user is due, not a session to push.
        let wait = CockpitClaudeGoalWaits.wait(for: context.identity.sessionID)
        let recent = transcript.messages.suffix(8)
        var messages = recent.map { message in
            let speaker = message.role == .user ? "Nutzer" : "Claude"
            return "\(speaker): \(String(message.text.prefix(1500)))"
        }
        if let wait {
            messages.append(CockpitClaudeGoalWaits.coordinatorNote(for: wait))
        }
        var snapshot = OrchestrationRuntimeSnapshot(
            identity: context.identity, revision: transcript.revision + (wait == nil ? "" : "|wait"),
            activeTurnID: transcript.isWorking ? Self.turnID : nil,
            // A wait on an active schedule is no input request; the schedule wakes the session.
            status: wait.map { $0.waitsOnSchedule() ? "idle" : "waitingOnUserInput" }
                ?? (transcript.isWorking ? "active" : "idle"),
            // `goal` stays empty: the controller reads it as a native Codex goal; the note carries it.
            goal: nil, goalStatus: wait == nil ? Self.goalStatus(of: transcript) : "waitingForUser",
            recentMessages: messages, capturedAt: Date(),
            // Without them the coordinator cannot tell which model a Claude tile runs or choose one.
            configuredModel: context.model, configuredProvider: ClaudeModelCatalog.provider,
        )
        let turn = transcript.userTurnAt(in: context.identity.sessionID)
        snapshot.lastUserTurnAt = turn
        // Its prompt may be a paste or a dialog's answer, which `messages` leaves out: dates decide.
        snapshot.messagesBeforeUserTurn = turn.map { turn in recent.count { ($0.date ?? .distantPast) < turn } }
        return snapshot
    }

    /// With a model the coordinator chose automatically, the tile first resumes on it.
    public func deliver(
        _ decision: OrchestrationDecision, model: OrchestrationModelSelection? = nil, now: Date = Date(),
    ) async throws -> OrchestrationDeliveryReceipt {
        guard let context = contexts[decision.target], let sender else { throw OrchestrationError.notManaged }
        let sessionID = decision.target.sessionID
        var applied: OrchestrationModelSelection?
        if let model, model != context.model, let modelSwitcher,
           now.timeIntervalSince(lastModelSwitch[sessionID] ?? .distantPast) >= Self.modelSwitchInterval {
            if try await modelSwitcher(sessionID, model) {
                lastModelSwitch[sessionID] = now
                contexts[decision.target] = context.withModel(model)
                applied = model
            }
        }
        try await sender(
            decision.target.sessionID, decision.deliveredInstruction ?? decision.proposal,
            decision.actionKind == .userReply, decision.id,
        )
        return .init(turnID: Self.turnID, appliedModel: applied, recipient: "Claude", hasTurnID: false)
    }

    public func turnResponse(for context: OrchestrationSessionContext, marker: String) throws
        -> OrchestrationTurnResponse? {
        guard let response = try read(context).response(after: marker) else {
            return .init(text: nil, isComplete: false)
        }
        return .init(text: response.text, isComplete: response.isComplete)
    }

    public func events() -> AsyncStream<OrchestrationRuntimeEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<OrchestrationRuntimeEvent>.makeStream()
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.removeSubscriber(id) } }
        return stream
    }

    static let turnID = "claude"

    /// Claude's own `/goal`, not a native Codex goal: "active", "complete" or "none"; nil when the
    /// transcript read shows no goal notice at all. Without it the coordinator kept asking to close a
    /// native goal a Claude tile never had (13 of 21 decisions superseded on 28.09.).
    static func goalStatus(of transcript: ClaudeTranscript) -> String? {
        if transcript.hasActiveGoal {
            return "active"
        }
        guard transcript.hasGoalNotice else { return nil }
        return transcript.achievedGoal != nil ? "complete" : "none"
    }

    private func read(_ context: OrchestrationSessionContext) throws -> ClaudeTranscript {
        guard let threadID = context.identity.threadID, let sessionID = UUID(uuidString: threadID)
        else { throw OrchestrationError.unavailable }
        let directory = configurationDirectories[context.identity.accountID]
        // Size, modification date and inode, like the shared `ReadCache` checks before a hit.
        let stamp = ClaudeTranscript.fileStamp(
            sessionID: sessionID, workingDirectory: context.workingDirectory, configurationDirectory: directory,
        )
        parsedClock &+= 1
        if let stamp, let cached = parsed[context.identity], cached.stamp == stamp {
            parsed[context.identity]?.use = parsedClock
            return cached.transcript
        }
        guard let transcript = ClaudeTranscript.read(
            sessionID: sessionID, workingDirectory: context.workingDirectory, configurationDirectory: directory,
        ) else { throw OrchestrationError.unavailable }
        if let stamp {
            parsed[context.identity] = (stamp, transcript, parsedClock)
            if parsed.count > Self.parsedLimit, let oldest = parsed.min(by: { $0.value.use < $1.value.use }) {
                parsed[oldest.key] = nil
            }
        }
        return transcript
    }

    private func currentRevision(_ context: OrchestrationSessionContext) throws -> String {
        guard let threadID = context.identity.threadID, let sessionID = UUID(uuidString: threadID),
              let revision = ClaudeTranscript.currentRevision(
                  sessionID: sessionID, workingDirectory: context.workingDirectory,
                  configurationDirectory: configurationDirectories[context.identity.accountID],
              )
        else { throw OrchestrationError.unavailable }
        return revision
    }

    /// Claude writes its transcript as it works; a changed size is reported like a Codex event.
    private func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            // Abfrageschleife: 10 s Takt auf das Transkript des laufenden Workers; Grenze: nur laufende Worker, Ablösung wäre ein vnode-Dateimonitor.
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func pollOnce() {
        for (identity, context) in contexts {
            guard let threadID = identity.threadID, let revision = try? currentRevision(context),
                  revisions.updateValue(revision, forKey: identity) != revision
            else { continue }
            for continuation in subscribers.values {
                continuation.yield(.changed(accountID: identity.accountID, threadID: threadID))
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }
}
