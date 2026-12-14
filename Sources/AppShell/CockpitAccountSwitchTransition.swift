import CoreDomain
import Foundation
import ProjectFeature

/// Only the account transfer carrying this object may advance its admitted source and frontend.
@MainActor
final class CockpitAccountSwitchTransition {
    struct Frontend: Equatable {
        let lifecycleID: ObjectIdentifier?
        let isRunning: Bool
        let pid: Int32?
        let birth: Date?
        let lastUserKey: Date?
        let inputGeneration: UInt64?

        @MainActor static func observe(_ runtime: WorkspaceSessionRuntime?) -> Self {
            let lifecycle = runtime?.lifecycle
            let pid = lifecycle?.processIdentifier
            return .init(
                lifecycleID: lifecycle.map(ObjectIdentifier.init), isRunning: lifecycle?.isRunning == true,
                pid: pid, birth: pid.flatMap(ProcessAncestry.startDate),
                lastUserKey: lifecycle?.lastUserKeystroke, inputGeneration: lifecycle?.userInputGeneration,
            )
        }
    }

    let source: WorkspaceSession
    let replacement = WorkspaceSessionReplacementReceipt()
    let target: SessionRuntimeTarget
    private let frontend: Frontend
    private var expected: WorkspaceSession
    private(set) var moved = false

    init(source: WorkspaceSession, target: SessionRuntimeTarget, frontend: Frontend) {
        self.source = source; self.target = target; self.frontend = frontend
        expected = source
    }

    func matches(_ session: WorkspaceSession, frontend current: Frontend) -> Bool {
        let ownedLaunch = moved && current.isRunning
            && replacement.confirmsOwnedLaunch(pid: current.pid, birth: current.birth)
        guard RuntimeSwitchSourceBinding(session) == RuntimeSwitchSourceBinding(expected),
              session.projectID == expected.projectID,
              session.instructions == expected.instructions
              || (ownedLaunch && replacement.confirmsOwnedInstructions(session)),
              session.computerUsePolicy == expected.computerUsePolicy,
              current.lifecycleID == frontend.lifecycleID, current.lastUserKey == frontend.lastUserKey,
              current.inputGeneration == frontend.inputGeneration else { return false }
        if current.isRunning {
            if !moved, frontend.isRunning, let pid = frontend.pid, let birth = frontend.birth,
               current.pid == pid, current.birth == birth {
                return true
            }
            return ownedLaunch
        }
        return current.pid == nil && ownsStoppedSource
    }

    /// Called only after this transfer's source stop returned successfully.
    func recordSourceStop() {
        if let pid = frontend.pid, let birth = frontend.birth {
            replacement.recordOwnedStop(pid: pid, birth: birth)
        }
    }

    func requireSource(_ original: WorkspaceSession, targetAccountID: AccountID) throws {
        guard !moved, target.accountID == targetAccountID,
              RuntimeSwitchSourceBinding(original) == RuntimeSwitchSourceBinding(source),
              original.projectID == source.projectID, original.instructions == source.instructions,
              original.computerUsePolicy == source.computerUsePolicy else {
            throw RuntimeSwitchPreviewError.sourceChanged
        }
    }

    /// Native transfer/target validation already succeeded; no suspension precedes the descriptor write.
    func recordTarget(_ session: WorkspaceSession, replacing original: WorkspaceSession) throws {
        try requireSource(original, targetAccountID: session.accountID)
        let targetSession = source.movedToAccount(target.accountID, name: session.account)
            .withConfiguredModel(target.model, reasoning: target.reasoningEffort ?? source.reasoning)
        guard ownsStoppedSource,
              RuntimeSwitchSourceBinding(session) == RuntimeSwitchSourceBinding(targetSession),
              session.projectID == source.projectID, session.instructions == source.instructions,
              session.computerUsePolicy == source.computerUsePolicy else {
            throw RuntimeSwitchPreviewError.sourceChanged
        }
        expected = session
        moved = true
    }

    private var ownsStoppedSource: Bool {
        frontend.isRunning
            ? replacement.confirmsOwnedStop(pid: frontend.pid, birth: frontend.birth)
            : frontend.pid == nil
    }
}

extension CockpitRootView {
    func accountSwitchTransition(
        _ source: WorkspaceSession, choice: CockpitLimitSwitch.Choice,
    ) -> CockpitAccountSwitchTransition? {
        guard !source.isClaudeSession, !ClaudeSessionSupport.isClaude(choice.accountID),
              source.accountID != choice.accountID else { return nil }
        return .init(
            source: source, target: .init(
                provider: .codex, accountID: choice.accountID, model: choice.model, reasoningEffort: choice.effort,
            ), frontend: .observe(runtimeStore.runtime(for: source.id)),
        )
    }

    func accountSwitchIsCurrent(_ transition: CockpitAccountSwitchTransition) -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == transition.source.id }) else { return false }
        return transition.matches(session, frontend: .observe(runtimeStore.runtime(for: session.id)))
            && !userPausedGoal(transition.source) && !userPausedGoal(session)
    }
}
