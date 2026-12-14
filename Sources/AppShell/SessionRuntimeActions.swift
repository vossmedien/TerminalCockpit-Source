import CoreDomain
import Foundation
import SessionFeature

/// The badge menu's changes, through the paths the Cockpit already has. Model and effort never
/// go in as `/model` or `/effort`: Claude Code 2.1.285 saves those as the account's default for
/// every new session. Claude restarts with `--resume` instead, Codex takes them natively.
extension CockpitRootView {
    var sessionRuntimeControl: SessionRuntimeControl {
        SessionRuntimeControl(
            models: { id in
                guard let session = windowRegistry.hotSession(for: id) else { return [] }
                return await loadRuntimeModels(session.accountID)
            },
            isClaude: { id in windowRegistry.hotSession(for: id)?.isClaudeSession == true },
            provider: { id in
                guard let session = windowRegistry.hotSession(for: id) else { return .codex }
                return runtimeSwitchRequest(for: session).runtimeTarget.provider
            },
            select: { id, model, effort in selectRuntime(id, model: model, effort: effort) },
            setFast: { id, on in setFastMode(id, on) },
            setUltracode: { id, on in setUltracode(id, on) },
        )
    }

    func selectRuntime(_ sessionID: SessionID, model: String, effort: String?) {
        guard let session = windowRegistry.hotSession(for: sessionID) else { return }
        let request = runtimeSwitchRequest(for: session)
        let current = request.runtimeTarget
        let target = SessionRuntimeTarget(
            provider: current.provider, accountID: current.accountID, model: model, reasoningEffort: effort,
        )
        executeRuntimeSwitch(request, to: target, options: .init())
    }

    /// Claude takes Fast mode as a launch setting, so the tile resumes with it; Codex sets its
    /// "priority" tier natively for a managed thread, else resumes with it.
    func setFastMode(_ sessionID: SessionID, _ on: Bool) {
        guard let session = windowRegistry.hotSession(for: sessionID) else { return }
        let key = session.isClaudeSession ? sessionID.rawValue.uuidString : session.threadID
        guard let key else { return }
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        SessionSpeedStore.set(.fast, on, for: key)
        Task {
            do {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                if session.isClaudeSession {
                    try await relaunchClaude(session, model: session.model, effort: session.reasoning)
                } else if let context = orchestration?.currentContext(forSession: sessionID),
                          !context.usesTerminalInput,
                          let orchestrationConnector {
                    try await orchestrationConnector.updateFastMode(for: context, enabled: on)
                } else if session.model != "Standardmodell", let reference = modelSwitchReference(for: session) {
                    // Same model: a native refresh that applies the tier, not a runtime switch (kind none).
                    try await performNativeModelChange(
                        session, reference: reference,
                        selection: .init(model: session.model, reasoningEffort: session.reasoning),
                        policy: .waitForCompletion,
                    )
                }
                await refreshSessionRuntimes()
            } catch {
                SessionSpeedStore.set(.fast, !on, for: key)
                if session.isClaudeSession {
                    await recoverOriginalClaudeAfterSwitch(session, permit: permit)
                }
                showSessionError(error)
            }
        }
    }

    /// Ultracode is applied via `--settings` on relaunch (`ClaudeSpeedSettings`), never typed as
    /// `/effort ultracode` into the composer (TC#268 P8, measured on Claude Code 2.1.337).
    func setUltracode(_ sessionID: SessionID, _ on: Bool) {
        guard let session = windowRegistry.hotSession(for: sessionID), session.isClaudeSession else {
            return
        }
        let key = sessionID.rawValue.uuidString
        guard runtimeStore.runtime(for: sessionID)?.lifecycle.isRunning == true else {
            SessionSpeedStore.set(.ultracode, on, for: key)
            return
        }
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        SessionSpeedStore.set(.ultracode, on, for: key)
        let effort = SessionRuntimeActionsPolicy.ultracodeEffort(current: session.reasoning, enabled: on)
        Task {
            do {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try await relaunchClaude(session, model: session.model, effort: effort)
                let state = on ? "on" : "off"
                CockpitOrchestrationLog.logger.notice(
                    "ultracode \(state, privacy: .public) via relaunch (no slash): \(key, privacy: .public)",
                )
                await refreshSessionRuntimes()
            } catch {
                SessionSpeedStore.set(.ultracode, !on, for: key)
                await recoverOriginalClaudeAfterSwitch(session, permit: permit)
                WatchdogSlashFallback.record(
                    kind: .ultracode, sessionID: sessionID, typedFallback: false,
                    reason: "Relaunch fehlgeschlagen (\(error.localizedDescription)); Einstellung zurückgesetzt",
                )
                showSessionError(error)
            }
        }
    }
}

enum SessionRuntimeActionsPolicy {
    /// Turning ultracode off also clears a legacy `"ultracode"` reasoning value so `--effort ultracode`
    /// is not passed back on relaunch.
    static func ultracodeEffort(current: String, enabled: Bool) -> String {
        (!enabled && current == "ultracode") ? "Standard" : current
    }
}
