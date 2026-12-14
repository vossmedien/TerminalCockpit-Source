import CoreDomain
import Foundation
import OpenCodeAdapter
import SessionFeature

/// An OpenCode account keeps its sessions in its own home: another account can never continue the
/// source's native session. The target therefore starts a new conversation, named up front in OpenCode's
/// own form (`runtimeSwitchTargetReference`, launched with `--session`), and the handover package goes in
/// as that conversation's **first prompt** — the TUI without an input never creates a session, so waiting
/// for one before the package would wait for the package itself (review A, 3.11.2026).
extension CockpitRootView {
    /// The named session exists and its first user message is the package: the proof that the target runs
    /// exactly this task. `expected` keeps it unambiguous even with several tiles in the folder (review B).
    /// False leaves the switch to its existing rollback.
    func confirmSwitchedOpenCodeTarget(_ target: WorkspaceSession, prompt: String) async -> Bool {
        guard target.isOpenCodeSession, let session = target.threadID,
              OpenCodeSessionIdentifier.isNative(session),
              let lookup = try? await OpenCodeSessionSupport.tileConfiguration(
                  tile: target.id, model: target.model, directory: URL(fileURLWithPath: target.path),
                  home: openCodeHomeOverride, account: target.accountID,
              ) else { return false }
        let expected = OpenCodeLaunchPlanner.submittedPrompt(prompt)
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while ContinuousClock.now < deadline, !Task.isCancelled {
            let carries = await Task.detached(priority: .userInitiated) {
                OpenCodeSessionLookup.carries(
                    executable: lookup.executable, environment: lookup.environment,
                    directory: lookup.workingDirectory, sessionID: session, expected: expected,
                )
            }.value
            if carries {
                return true
            }
            try? await Task.sleep(for: .seconds(2))
        }
        CockpitOrchestrationLog.logger.notice(
            "opencode switch target not confirmed: \(target.id.rawValue.uuidString, privacy: .public)",
        )
        return false
    }

    /// The prompt a target launch carries: the whole handover package goes in as the first input for a
    /// new OpenCode conversation, and nothing for every other target or a resumed one (review A).
    nonisolated static func openCodeLaunchPrompt(
        target: WorkspaceSession, resumes: Bool, package: String,
    ) -> String? {
        target.isOpenCodeSession && !resumes ? package : nil
    }

    /// The switch may only count as applied on a bound target: an unbound tile is invisible to the
    /// journal, `cockpit_report` and the limit reader, so its "success" would be hollow (review C).
    nonisolated static func openCodeSwitchAccepts(boundThread: String?, packageDelivered: Bool) -> Bool {
        guard let boundThread, !boundThread.isEmpty else { return false }
        return packageDelivered
    }
}
