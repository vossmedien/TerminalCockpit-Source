import CoreDomain

extension CockpitRootView {
    func isReopenedWorkerProtected(_ session: WorkspaceSession, link: WorkerLink?) -> Bool {
        CockpitWorkerReopenProtection.shared.isProtected(id: session.id, link: link)
    }

    func isReopenedProcessProtected(_ session: WorkspaceSession, link: WorkerLink?) -> Bool {
        guard isReopenedWorkerProtected(session, link: link),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning else { return false }
        return lifecycle.lastUserKeystroke != nil || (lifecycle.userInputGeneration ?? 0) > 0
    }
}
