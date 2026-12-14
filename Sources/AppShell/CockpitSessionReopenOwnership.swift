import Foundation
import ProjectFeature

extension CockpitSessionReopenControl {
    static func repaired(_ session: WorkspaceSession, path: String) -> WorkspaceSession {
        .init(
            id: session.id,
            threadID: session.threadID,
            projectID: session.projectID,
            accountID: session.accountID,
            historyAccountID: session.historyAccountID,
            project: session.project,
            session: session.session,
            account: session.account,
            model: session.model,
            reasoning: session.reasoning,
            permissions: session.permissions,
            memory: session.memory,
            computerUsePolicy: session.computerUsePolicy,
            path: path,
            activity: .ready,
            instructions: session.instructions,
            transcript: session.transcript,
            updatedAt: session.updatedAt,
            restoration: .pending,
            handoffOrigin: session.handoffOrigin,
        )
    }

    static func sameBinding(
        _ expected: WorkspaceSession, _ current: WorkspaceSession, restrictedLead _: Bool = false,
    ) -> Bool {
        CockpitRootView.sameCompanionInstructionBinding(expected, current)
            && expected.model == current.model && expected.reasoning == current.reasoning
    }

    static func ownsStoppedRecovery(
        wasRunning: Bool, previousPID: Int32?, previousBirth: Date?, currentPID: Int32?,
        receipt: WorkspaceSessionReplacementReceipt,
    ) -> Bool {
        // A stopped tile has no process to stop and therefore cannot produce a stop receipt.
        if !wasRunning {
            return previousPID == nil && currentPID == nil
        }
        return receipt.confirmsOwnedStop(pid: previousPID, birth: previousBirth)
    }

    static func ownsLaunchedRecovery(
        wasRunning: Bool, previousPID: Int32?, previousBirth: Date?, currentPID: Int32?, currentBirth: Date?,
        receipt: WorkspaceSessionReplacementReceipt,
    ) -> Bool {
        guard receipt.confirmsOwnedLaunch(pid: currentPID, birth: currentBirth),
              currentPID != previousPID || currentBirth != previousBirth else { return false }
        return wasRunning ? receipt.confirmsOwnedStop(pid: previousPID, birth: previousBirth)
            : previousPID == nil && previousBirth == nil
    }

    static func recoveryProcessIsCurrent(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        wasRunning: Bool, previousPID: Int32?, previousBirth: Date?, receipt: WorkspaceSessionReplacementReceipt,
    ) -> Bool {
        if runtime.lifecycle.isRunning {
            return originalRecoveryProcessIsCurrent(
                session, runtime: runtime, pid: previousPID, birth: previousBirth,
            ) || ownsLaunchedRecovery(
                wasRunning: wasRunning, previousPID: previousPID, previousBirth: previousBirth,
                currentPID: runtime.lifecycle.processIdentifier,
                currentBirth: runtime.lifecycle.processIdentifier.flatMap(ProcessAncestry.startDate), receipt: receipt,
            )
        }
        return ownsStoppedRecovery(
            wasRunning: wasRunning, previousPID: previousPID, previousBirth: previousBirth,
            currentPID: runtime.lifecycle.processIdentifier, receipt: receipt,
        )
    }
}
