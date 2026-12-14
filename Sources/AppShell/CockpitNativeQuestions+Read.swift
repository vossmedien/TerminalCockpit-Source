import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// Event-driven native observation, independent of the bounded historical refresh rotation.
    /// The adapter already owns this connection; subscribing never starts or resumes a runtime.
    func observeNativeQuestions(_ session: WorkspaceSession, commands: SessionCommandCoordinator) async {
        guard let threadID = session.threadID, let runtime = runtimeStore.runtime(for: session.id),
              runtime.lifecycle.isRunning, let pid = runtime.lifecycle.processIdentifier else { return }
        if let watch = CockpitNativeQuestions.watches[session.id],
           watch.matches(session, runtime: runtime, pid: pid) {
            return
        }
        CockpitNativeQuestions.watches.removeValue(forKey: session.id)?.task.cancel()
        CockpitNativeQuestions.liveEntries[session.id] = nil
        guard let stream = await nativeQuestionStream(session, commands: commands) else { return }
        let watchID = UUID()
        let task = Task { @MainActor in
            for await snapshot in stream {
                guard !Task.isCancelled, snapshot.threadID == threadID,
                      let current = workspaceSessions.first(where: { $0.id == session.id }),
                      current.accountID == session.accountID, current.threadID == threadID,
                      current.effectiveHistoryAccountID == session.effectiveHistoryAccountID,
                      current.path == session.path, runtimeStore.runtime(for: session.id) === runtime,
                      runtime.lifecycle.isRunning, runtime.lifecycle.processIdentifier == pid else { break }
                let target = await nativeInstructionTarget(current)
                guard !Task.isCancelled, target.runtimeRevision != nil,
                      CockpitNativeQuestions.watches[session.id]?.id == watchID,
                      let latest = currentNativeQuestionSession(
                          target, historyAccountID: session.effectiveHistoryAccountID, runtime: runtime, pid: pid,
                      ), latest.path == session.path, latest.permissions == session.permissions else { break }
                CockpitNativeQuestions.liveEntries[session.id] = .init(
                    target: target, historyAccountID: session.effectiveHistoryAccountID,
                    runtimeID: ObjectIdentifier(runtime),
                    processIdentifier: pid, snapshot: snapshot,
                )
                // The existing question loop consumes this state; no extra scheduler or tool worker.
                reconcileAsyncQuestionClosures(target: target, snapshot: snapshot)
            }
            if CockpitNativeQuestions.watches[session.id]?.id == watchID {
                CockpitNativeQuestions.watches[session.id] = nil
                CockpitNativeQuestions.liveEntries[session.id] = nil
            }
        }
        CockpitNativeQuestions.watches[session.id] = .init(
            id: watchID, session: session, processIdentifier: pid, runtimeID: ObjectIdentifier(runtime), task: task,
        )
    }

    private func nativeQuestionStream(
        _ session: WorkspaceSession, commands: SessionCommandCoordinator,
    ) async -> AsyncStream<CodexNativeWaitingSnapshot>? {
        guard let threadID = session.threadID else { return nil }
        do {
            if let stream = try await commands.nativeAsyncQuestionEvents(
                accountID: session.accountID,
                threadID: threadID,
            ) {
                return stream
            }
            guard let binding = CockpitNativeQuestions.connections[session.id],
                  binding.session.accountID == session.accountID, binding.session.threadID == threadID,
                  binding.session.effectiveHistoryAccountID == session.effectiveHistoryAccountID,
                  binding.session.projectID == session.projectID, binding.session.path == session.path,
                  binding.session.permissions == session.permissions else { return nil }
            // Account source replacement can lose its observer while the exact session server
            // stays alive. Rebind this known transport only; never create a backend or replay history.
            try await commands.bindNativeQuestionSession(
                accountID: session.accountID, threadID: threadID, connection: binding.transport,
            )
            return try await commands.nativeAsyncQuestionEvents(accountID: session.accountID, threadID: threadID)
        } catch { return nil }
    }

    func readNativeQuestion(_ session: WorkspaceSession, commands: SessionCommandCoordinator) async {
        guard let threadID = session.threadID, let runtime = runtimeStore.runtime(for: session.id),
              let pid = runtime.lifecycle.processIdentifier else { return }
        let coordinator = orchestration?
            .nativeDisplaySnapshots(observedAfter: Date().addingTimeInterval(-90))[session.id]
        let previous = CockpitNativeQuestions.presentationActivity(
            for: session, runtime: runtime, coordinator: coordinator,
        )
        defer {
            if previous != CockpitNativeQuestions.presentationActivity(
                for: session, runtime: runtime, coordinator: coordinator,
            ) {
                sessionGoalUIRevision += 1
            }
        }
        await readNativeQuestion(session, commands: commands, runtime: runtime, threadID: threadID, pid: pid)
    }

    private func readNativeQuestion(
        _ session: WorkspaceSession, commands: SessionCommandCoordinator,
        runtime: WorkspaceSessionRuntime, threadID: String, pid: Int32,
    ) async {
        let historyAccountID = session.effectiveHistoryAccountID
        let target = await nativeInstructionTarget(session)
        guard target.runtimeRevision != nil,
              currentNativeQuestionSession(target, historyAccountID: historyAccountID, runtime: runtime, pid: pid) !=
              nil
        else {
            CockpitNativeQuestions.entries[session.id] = nil
            return
        }
        do {
            let readStartedAt = Date()
            let snapshot = try await commands.nativeWaitingSnapshot(accountID: session.accountID, threadID: threadID)
            guard let current = currentNativeQuestionSession(
                target, historyAccountID: historyAccountID, runtime: runtime, pid: pid,
            ) else {
                CockpitNativeQuestions.entries[session.id] = nil
                return
            }
            let observedTarget = await nativeInstructionTarget(current)
            guard observedTarget == target,
                  currentNativeQuestionSession(
                      target, historyAccountID: historyAccountID, runtime: runtime, pid: pid,
                  ) != nil,
                  let snapshot, snapshot.threadID == threadID,
                  snapshot.pending == nil || snapshot.pending?.threadID == threadID else {
                CockpitNativeQuestions.entries[session.id] = nil
                return
            }
            CockpitNativeQuestions.entries[session.id] = .init(
                target: target, historyAccountID: historyAccountID,
                runtimeID: ObjectIdentifier(runtime), processIdentifier: pid, snapshot: snapshot,
                readStartedAt: readStartedAt,
            )
        } catch {
            CockpitNativeQuestions.entries[session.id] = nil
        }
    }

    private func currentNativeQuestionSession(
        _ target: NativeInstructionTarget, historyAccountID: AccountID,
        runtime: WorkspaceSessionRuntime, pid: Int32,
    ) -> WorkspaceSession? {
        guard let current = workspaceSessions.first(where: { $0.id == target.sessionID }),
              CockpitNativeQuestions.matches(session: current, target: target, historyAccountID: historyAccountID),
              runtimeStore.runtime(for: target.sessionID) === runtime,
              runtime.lifecycle.isRunning, runtime.lifecycle.processIdentifier == pid else { return nil }
        return current
    }
}
