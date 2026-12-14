import ClaudeCLIAdapter
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature

/// When a session may take input from the Cockpit. A tile in view is judged by its screen. A
/// tile out of view has only a fixed-size mirror that does not follow Claude's TUI: a trust,
/// permission or question prompt there is invisible, and pasting plus Return would answer it.
/// So Claude out of view is ready only on evidence outside the screen (`ClaudeIdleEvidence`),
/// checked again with the tile's typing lock held and before every Return. No timed fallback.
/// Codex keeps its screen rule.
enum ClaudeIdleEvidence {
    static func apiIsIdle(_ input: ClaudeAPIInputReceipt?, ownsDraft: Bool = false) -> Bool {
        guard let input else { return false }
        return input.ready || ownsDraft
    }

    /// The current process drew its status line (the trust prompt is behind it) and the transcript
    /// ends on a finished turn, end_turn or turn_duration, so no tool waits for a permission, with
    /// no question dialog open; an active goal between turns counts as idle too. A conversation
    /// without a transcript yet is idle once the status line shows. A transcript last written
    /// before the current process started ends on a turn the restart cut off: nothing runs there.
    static func isIdle(_ transcript: ClaudeTranscript?, drawnSinceStart: Bool, processStart: Date? = nil) -> Bool {
        guard drawnSinceStart else { return false }
        guard let transcript else { return true }
        if let processStart, let modifiedAt = transcript.modifiedAt, modifiedAt < processStart {
            return true
        }
        return !transcript.isWorking && transcript.pendingQuestion == nil
    }
}

extension CockpitRootView {
    /// Queued input goes in only once the session is ready for it.
    func takesQueuedInput(_ session: WorkspaceSession, lifecycle: TerminalLifecycleController) async -> Bool {
        if ClaudeAccountsController.shared.isAPI(session.accountID) {
            return await ClaudeIdleEvidence.apiIsIdle(claudeAPIConsoleInput(session.id))
        }
        if lifecycle.showsLiveScreen || !session.isClaudeSession {
            return WorkerInputReadiness.isReady(lifecycle.liveScreenText)
        }
        return await claudeIsIdleOutOfView(session.id)
    }

    /// For a Claude tile out of view: throws `SessionInputNotReady` unless it is provably idle.
    /// nil for tiles in view, whose screen the typing guards read.
    func outOfViewCheck(_ sessionID: SessionID) -> (@MainActor () async throws -> Void)? {
        guard runtimeStore.runtime(for: sessionID)?.lifecycle.showsLiveScreen == false,
              windowRegistry.hotSession(for: sessionID)?.isClaudeSession == true
        else { return nil }
        return {
            guard await claudeIsIdleOutOfView(sessionID) else { throw SessionInputNotReady() }
        }
    }

    /// The checks an input runs with the tile's lock held and before every Return: the caller's own,
    /// and for Claude out of view the idle evidence. Which of the two rules applies, and whether the
    /// transcript confirms the input, was decided by the tile's visibility at the start; a tile that
    /// moved into or out of view meanwhile is not typed into, the caller plans the input anew.
    func typingCheck(
        _ sessionID: SessionID, and wanted: (@MainActor () async throws -> Void)? = nil,
    ) -> (@MainActor () async throws -> Void) {
        let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle
        let startedInView = lifecycle?.showsLiveScreen
        let outOfView = outOfViewCheck(sessionID)
        return {
            guard lifecycle?.showsLiveScreen == startedInView else { throw SessionInputNotReady() }
            try await wanted?()
            try await outOfView?()
        }
    }

    func claudeIsIdleOutOfView(_ sessionID: SessionID) async -> Bool {
        if let session = windowRegistry.hotSession(for: sessionID),
           ClaudeAccountsController.shared.isAPI(session.accountID) {
            let input = await claudeAPIConsoleInput(sessionID)
            let owned = ClaudeUnsentMessages.pending[sessionID].map {
                CockpitClaudeAPIInput.ownsDraft($0, sessionID: sessionID, store: runtimeStore)
            } == true
            return ClaudeIdleEvidence.apiIsIdle(input, ownsDraft: owned)
        }
        guard !ClaudeActivityMonitor.shared.working.contains(sessionID),
              let session = windowRegistry.hotSession(for: sessionID),
              let pid = runtimeStore.runtime(for: sessionID)?.lifecycle.processIdentifier,
              let started = ProcessAncestry.startDate(of: pid)
        else { return false }
        let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let (drawn, transcript) = await Task.detached(priority: .utility) {
            let drawn = ClaudeUsageBridge.statusLineDate(forTile: sessionID.rawValue)
            let transcript = conversation.flatMap {
                ClaudeTranscript.read(
                    sessionID: $0, workingDirectory: directory, configurationDirectory: configuration,
                    tailBytes: 300_000,
                )
            }
            return (drawn, transcript)
        }.value
        return ClaudeIdleEvidence.isIdle(
            transcript, drawnSinceStart: (drawn ?? .distantPast) > started, processStart: started,
        )
    }

    func claudeAPIConsoleInput(_ sessionID: SessionID) async -> ClaudeAPIInputReceipt? {
        guard let session = windowRegistry.hotSession(for: sessionID),
              ClaudeAccountsController.shared.isAPI(session.accountID),
              let runtime = runtimeStore.runtime(for: sessionID), runtime.lifecycle.isRunning,
              let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
              let pid = runtime.lifecycle.processIdentifier, let started = ProcessAncestry.startDate(of: pid),
              let generation = runtime.lifecycle.userInputGeneration else { return nil }
        let binding = SessionGoalBinding(session)
        let input = await Task.detached(priority: .utility) {
            ClaudeUsageBridge.apiConsoleInput(
                tile: sessionID.rawValue, conversation: conversation, process: pid, startedAt: started,
            )
        }.value
        guard let current = windowRegistry.hotSession(for: sessionID), binding.matches(current),
              runtimeStore.runtime(for: sessionID) === runtime, runtime.lifecycle.isRunning,
              runtime.lifecycle.processIdentifier == pid, ProcessAncestry.startDate(of: pid) == started,
              runtime.lifecycle.userInputGeneration == generation else { return nil }
        return input
    }

    static func matchesNativeTarget(_ receipt: NativeInstructionReceipt, actual: NativeInstructionTarget) -> Bool {
        let expected = receipt.target
        return expected.sessionID == actual.sessionID && expected.projectID == actual.projectID
            && expected.accountID == actual.accountID && expected.engineIdentifier == actual.engineIdentifier
            && receipt.dispatchRuntimeRevision != nil && receipt.dispatchRuntimeRevision == actual.runtimeRevision
            && (expected.threadID ?? receipt.observedThreadID).map { $0 == actual.threadID } != false
    }
}
