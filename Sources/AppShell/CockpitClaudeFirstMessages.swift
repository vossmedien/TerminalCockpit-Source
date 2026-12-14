import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature

/// Handover messages a Claude tile still has to receive. They are kept until Claude's transcript
/// shows them, so a trust question, a slow start or an app restart cannot lose them.
@MainActor
enum CockpitClaudeFirstMessages {
    static let key = "cockpit.claude.pending-first-messages"
    static var lastAttempt: [SessionID: Date] = [:]
    static var attempts: [SessionID: Int] = [:]

    static func all(_ defaults: UserDefaults = .cockpit) -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    static let queuedKey = "cockpit.claude.pending-first-messages-queued-at"

    /// When a message was queued: only user messages after that count as its delivery.
    static func queuedAt(_ sessionID: SessionID, defaults: UserDefaults = .cockpit) -> Date? {
        let value = defaults.dictionary(forKey: queuedKey)?[sessionID.rawValue.uuidString]
        return ((value as? Double) ?? (value as? String).flatMap(Double.init)).map(Date.init(timeIntervalSince1970:))
    }

    static func set(_ text: String?, for sessionID: SessionID, defaults: UserDefaults = .cockpit) {
        var stored = all(defaults)
        stored[sessionID.rawValue.uuidString] = text
        defaults.set(stored, forKey: key)
        var queued = defaults.dictionary(forKey: queuedKey) ?? [:]
        queued[sessionID.rawValue.uuidString] = text == nil ? nil : Date().timeIntervalSince1970
        defaults.set(queued, forKey: queuedKey)
        lastAttempt[sessionID] = nil
        attempts[sessionID] = nil
    }
}

extension CockpitRootView {
    /// Delivers pending handover messages once Claude's input is ready (its status line reported
    /// this conversation), as the orchestrator's: over the tile's own socket, else typed with its
    /// header (ADR 0027). A relayed brief is done once the socket took it; for a typed one any user
    /// message after an attempt counts as delivered, since Claude may store a long paste
    /// differently. A second attempt follows after 90 seconds, never a third.
    /// `only`: under the launch hold, the tiles of the user's clicked board starts; the rest waits.
    func deliverPendingClaudeMessages(only: Set<SessionID>? = nil) async {
        let ready = await readyClaudeConversations()
        for (key, text) in CockpitClaudeFirstMessages.all() {
            if let only, UUID(uuidString: key).map({ only.contains(SessionID(rawValue: $0)) }) != true {
                continue
            }
            guard let id = UUID(uuidString: key).map(SessionID.init(rawValue:)),
                  let session = workspaceSessions.first(where: { $0.id == id }), session.isClaudeSession,
                  let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
                  CockpitClaudeFirstMessages.attempts[id, default: 0] < 2
            else {
                if let id = UUID(uuidString: key) {
                    CockpitClaudeFirstMessages.set(nil, for: SessionID(rawValue: id))
                }
                continue
            }
            guard !CockpitRuntimeSwitchTransactions.held.contains(id) else { continue }
            // Without an attempt in this run (e.g. after a restart) any user message counts.
            let since = CockpitClaudeFirstMessages.lastAttempt[id]
            let receivedSince = since ?? CockpitClaudeFirstMessages.queuedAt(id) ?? .distantPast
            if await claudeReceivedMessage(in: session, conversation: conversation, since: receivedSince, text: text) {
                CockpitClaudeFirstMessages.set(nil, for: id)
                continue
            }
            guard Date().timeIntervalSince(since ?? .distantPast) > 90, ready[id.rawValue] == conversation,
                  let lifecycle = runtimeStore.runtime(for: id)?.lifecycle, lifecycle.isRunning,
                  !CockpitClaudeTrustScreens.isAwaiting(id, lifecycle: lifecycle), claudeMayType(id)
            else { continue }
            CockpitClaudeFirstMessages.lastAttempt[id] = Date()
            CockpitClaudeFirstMessages.attempts[id, default: 0] += 1
            deliverFirstMessage(text, to: session)
        }
    }

    /// A brief the socket took is done. One that left no trace in the fresh session within the
    /// wait (no transcript either) did not start its turn and is typed with the header instead,
    /// never silently (TC#268 P5): the chat says once why (`typeFirstMessageAsFallback`).
    private func deliverFirstMessage(_ text: String, to session: WorkspaceSession) {
        let id = session.id
        CockpitQuestionLoop.runDetached(Self.claudeTypingSlot(id)) {
            let outcome = await relayOverOwnChannel(text, sender: .orchestrator, to: session)
            switch outcome {
            case .delivered, .held:
                CockpitClaudeFirstMessages.set(nil, for: id)
                if outcome == .held {
                    await noteRelay(outcome, sender: .orchestrator, session: session)
                }
            case .notYet:
                // Still starting or another input holds it: the next round tries again.
                CockpitClaudeFirstMessages.lastAttempt[id] = nil
                CockpitClaudeFirstMessages.attempts[id, default: 1] -= 1
            case .unavailable, .unconfirmed:
                try? await typeFirstMessageAsFallback(text, to: session, outcome: outcome)
            }
        }
    }

    /// The marked fallback of a first message: noted once per tile and text with its reason, then typed
    /// with the orchestrator's header (`typing`, else the ordinary path with readiness and lock).
    func typeFirstMessageAsFallback(
        _ text: String, to session: WorkspaceSession, outcome: SessionRelayOutcome,
        typing: ((String) async throws -> Void)? = nil,
    ) async throws {
        let reason: ClaudeTypedFallback.Reason = outcome == .unconfirmed
            ? .unconfirmed : ClaudeTypedFallback.relayReasons[session.id] ?? .noSocket
        await noteTypedFallback(
            key: "first:\(session.id.rawValue):\(text.hashValue)", reason: reason, sender: .orchestrator,
            session: session, firstMessage: true,
        )
        let marked = SessionInputSender.orchestrator.typed(text, claude: true)
        if let typing {
            try await typing(marked)
        } else {
            try await Self.typeIntoClaude(marked, sessionID: session.id, store: runtimeStore)
        }
    }

    /// A user message since `since`, or a relayed one that carries the text: a brief the socket
    /// took just before a restart is no user turn, and must not go out twice.
    private func claudeReceivedMessage(
        in session: WorkspaceSession, conversation: UUID, since: Date, text: String,
    ) async -> Bool {
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let from = since.addingTimeInterval(-2)
        return await Task.detached(priority: .utility) {
            let typed = ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )?.messages.contains { $0.role == .user && ($0.date ?? .distantPast) >= from } == true
            return typed || ClaudePeerTranscript.tail(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            ).map { ClaudePeerTranscript.receivedPeerMessage(carrying: text, since: from, in: $0) } == true
        }.value
    }
}

/// Whether a Claude tile's screen shows the trust question, read again only after new output (TC#81
/// E5d). The pass read every running Claude tile's viewport each tick (1909: 64 of the Claude slot's
/// 223 main-thread samples), though the screen cannot change without output. A read holds for the same
/// terminal, process and output sequence; a restart (new PID or terminal) or any output reads again.
@MainActor
enum CockpitClaudeTrustScreens {
    private struct Read {
        weak var lifecycle: TerminalLifecycleController?
        let processIdentifier: Int32?
        let sequence: Int
        let awaiting: Bool
    }

    private static var reads: [SessionID: Read] = [:]
    /// Viewport reads so far; a test reads it to prove one read per output.
    private(set) static var viewportReads = 0

    static func isAwaiting(_ id: SessionID, lifecycle: TerminalLifecycleController) -> Bool {
        if let read = reads[id], read.lifecycle === lifecycle,
           read.processIdentifier == lifecycle.processIdentifier, read.sequence == lifecycle.outputSequence {
            return read.awaiting
        }
        viewportReads += 1
        let awaiting = ClaudeTrustPrompt.isAwaiting(lifecycle.currentViewportText)
        reads[id] = Read(
            lifecycle: lifecycle, processIdentifier: lifecycle.processIdentifier,
            sequence: lifecycle.outputSequence, awaiting: awaiting,
        )
        return awaiting
    }

    static func retain(_ ids: Set<SessionID>) {
        reads = reads.filter { ids.contains($0.key) }
    }
}

extension CockpitRootView {
    /// Claude asks once per folder whether to trust it and does nothing until answered. The Cockpit
    /// only starts Claude in folders the user registered as projects, so it answers "Yes" there.
    func confirmClaudeTrustInProjects() {
        var running = Set<SessionID>()
        for session in workspaceSessions where session.isClaudeSession {
            guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else { continue }
            running.insert(session.id)
            guard CockpitClaudeTrustScreens.isAwaiting(session.id, lifecycle: runtime.lifecycle),
                  projectController.projects.contains(where: { session.path.hasPrefix($0.canonicalPath) })
            else { continue }
            runtime.confirmClaudeTrustPrompt()
        }
        CockpitClaudeTrustScreens.retain(running)
    }
}
