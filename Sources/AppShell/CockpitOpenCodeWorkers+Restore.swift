import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI
import SessionFeature
import TerminalAPI

extension CockpitRootView {
    /// Claude and OpenCode tiles keep their own conversation and restore through their own paths.
    func restoreOwnConversationSession(
        _ session: WorkspaceSession, focusAfterRestore: Bool, stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        continuesRestoredWork: Bool, replacementReceipt: WorkspaceSessionReplacementReceipt?,
        existingRetainedOnly: Bool,
    ) async {
        guard !session.isAntigravitySession else {
            return await restoreAntigravitySession(
                session, focusAfterRestore: focusAfterRestore, stillWanted: stillWanted,
            )
        }
        guard !session.isOpenCodeSession else {
            return await restoreOpenCodeSession(session, focusAfterRestore: focusAfterRestore, stillWanted: stillWanted)
        }
        await restoreClaudeSession(
            session, focusAfterRestore: focusAfterRestore, stillWanted: stillWanted,
            continuesRestoredWork: continuesRestoredWork, replacementReceipt: replacementReceipt,
            existingRetainedOnly: existingRetainedOnly,
        )
    }

    /// Reopens the tile's own OpenCode session; one that worked when the Cockpit quit gets the same
    /// continuation notice as every other provider's session (`CockpitTurnContinuation`).
    /// The caller's `stillWanted` (reopen grants, binding) and the work checks hold up to the launch itself.
    func restoreOpenCodeSession(
        _ session: WorkspaceSession, focusAfterRestore: Bool, stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
    ) async {
        guard stillWanted?(session) ?? true,
              let runtime = runtimeStore.runtime(for: session.id) ?? runtimeStore.materialize(session),
              !runtime.lifecycle.isRunning else { return }
        do {
            // The same provider-neutral checks as a Claude restore: stops, scope, reserve, `stillWanted`.
            let authorize = try await authorizedClaudeRestore(session, stillWanted: stillWanted, launch: nil)
            let thread = try await openCodeRestoreThread(session)
            try await authorize()
            // The role as of now: a changed role file applies at the resume, a user tile keeps none.
            try await prepareOpenCodeRole(
                session.id, account: session.accountID, directory: URL(fileURLWithPath: session.path), isWorker: false,
            )
            let goesOn = CockpitTurnContinuation.claim(session.id, covered: CockpitTurnContinuation.atLaunchCoversAll)
            let configuration = try await OpenCodeSessionSupport.launchConfiguration(
                .interactive(prompt: goesOn ? Self.continueAfterRestartMessage : nil, session: thread),
                directory: URL(fileURLWithPath: session.path), model: session.model, tileID: session.id,
                environment: ClaudeSessionSupport.loginEnvironment(), writesServiceDigest: true,
                account: session.accountID,
            )
            // A relaunch replaces an earlier failed attempt; its stale `.failed` must not outlive the new process.
            let restored = session.withOpenCodeThread(thread, activity: .starting, at: session.updatedAt)
            try await runtime.replaceDescriptor(
                restored, configuration: configuration, stillWanted: stillWanted, authorizeLaunch: authorize,
            )
            await handleRestorationOutcome(.restored(restored), for: session, focusAfterRestore: focusAfterRestore)
        } catch {
            await handleRestorationOutcome(
                .failed(.restoreFailure(for: error)),
                for: session, focusAfterRestore: focusAfterRestore,
            )
        }
    }
}

extension WorkspaceSession {
    /// The same tile with one more visible line; the transcript itself is immutable.
    func appendingTranscriptLine(_ line: TerminalPreviewLine) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID, historyAccountID: historyAccountID,
            project: project, session: session, account: account, model: model, reasoning: reasoning,
            permissions: permissions, memory: memory, computerUsePolicy: computerUsePolicy, path: path,
            activity: activity, instructions: instructions, transcript: transcript + [line], updatedAt: Date(),
            lastActivityAt: Date(), restoration: restoration, handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    func withOpenCodeThread(_ thread: String?, activity: Activity? = nil, at date: Date = Date()) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: thread, projectID: projectID, accountID: accountID, historyAccountID: historyAccountID,
            project: project, session: session, account: account, model: model, reasoning: reasoning,
            permissions: permissions, memory: memory, computerUsePolicy: computerUsePolicy, path: path,
            activity: activity ?? self.activity, instructions: instructions, transcript: transcript, updatedAt: date,
            lastActivityAt: date, restoration: .none, handoffOrigin: handoffOrigin,
            provider: .openCode,
        )
    }
}
