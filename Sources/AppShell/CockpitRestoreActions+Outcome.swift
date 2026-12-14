import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature
import TerminalAPI

extension CockpitRootView {
    func handleRestorationOutcome(
        _ outcome: WorkspaceRestoreOutcome,
        for session: WorkspaceSession,
        focusAfterRestore: Bool,
        recordsManualOpen: Bool = true,
    ) async {
        switch outcome {
        case let .restored(restored):
            replaceWorkspaceSession(restored)
            await persistAndSuperviseRestoredSession(restored)
            if focusAfterRestore {
                focusRunning(restored, recordsManualOpen: recordsManualOpen)
            }
        case let .failed(failure):
            windowRegistry.release(session.id, for: currentWindowID)
            handleRestoreFailure(failure, for: session, notify: focusAfterRestore)
        case .skipped:
            if focusAfterRestore {
                focusRunning(session, recordsManualOpen: recordsManualOpen)
            }
        }
    }

    private func handleRestoreFailure(
        _ failure: WorkspaceRestorationFailure, for session: WorkspaceSession, notify: Bool,
    ) {
        // An unattended restore has nobody to tell (`notify`); the tile's failure alone went unseen.
        CockpitOrchestrationLog.restoreFailed(session.id, failure)
        let presentedFailure = WorkspaceRestorationFailure.presentedRestoreFailure(failure)
        replaceWorkspaceSession(session.withRestorationFailure(presentedFailure))
        if notify {
            projectNotice = ProjectNotice(
                title: String(localized: "Session konnte nicht wiederhergestellt werden", bundle: .main),
                message: presentedFailure.message,
            )
        }
    }
}

extension WorkspaceRestorationFailure {
    /// A failed restore launch. A missing folder is the tile's removed worktree, not an unknown error.
    static func restoreFailure(for error: Error) -> Self {
        if case TerminalError.workingDirectoryIsMissing = error {
            return Self(
                message: error.localizedDescription, recovery: .repairWorkingDirectory, workingDirectoryRemoved: true,
            )
        }
        return Self(message: error.localizedDescription, recovery: .none)
    }

    /// The failure as the tile shows it: the message gains the next step, the classification stays.
    static func presentedRestoreFailure(_ failure: Self) -> Self {
        Self(
            message: "\(failure.message) \(restoreNextStep(for: failure.recovery))",
            recovery: failure.recovery,
            workingDirectoryRemoved: failure.workingDirectoryRemoved,
        )
    }

    private static func restoreNextStep(for recovery: Recovery) -> String {
        switch recovery {
        case .authenticate:
            String(localized: "Nächster Schritt: Account und Anmeldung prüfen.", bundle: .main)
        case .repairWorkingDirectory:
            String(localized: "Nächster Schritt: Startverzeichnis reparieren.", bundle: .main)
        case .none:
            String(localized: "Details prüfen und danach die Session erneut öffnen.", bundle: .main)
        }
    }
}
