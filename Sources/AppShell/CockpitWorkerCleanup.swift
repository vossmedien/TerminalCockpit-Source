import CoreDomain

extension CockpitRootView {
    /// Reopened workers remain protected for tile closure; process release and sleep additionally require
    /// a running CLI with genuine user input (`isReopenedProcessProtected`, TC#219).
    func isReopenedWorkerProtected(_ session: WorkspaceSession, link: WorkerLink?) -> Bool {
        CockpitWorkerReopenProtection.shared.isProtected(id: session.id, link: link)
    }

    /// TC#219: a reopened worker's CLI process stays held from release/sleep only while it actually runs
    /// and after genuine user input; a restored tile without a running process or untouched reopen does not hold.
    func isReopenedProcessProtected(_ session: WorkspaceSession, link: WorkerLink?) -> Bool {
        guard isReopenedWorkerProtected(session, link: link),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning else { return false }
        return lifecycle.lastUserKeystroke != nil || (lifecycle.userInputGeneration ?? 0) > 0
    }
}
