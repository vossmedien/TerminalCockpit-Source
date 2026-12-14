import Foundation

extension CockpitRootView {
    func claimRestoreWindow(_ session: WorkspaceSession, focusAfterRestore: Bool) -> Bool {
        guard windowRegistry.claim(session.id, for: currentWindowID) else {
            if focusAfterRestore {
                projectNotice = ProjectNotice(
                    title: String(localized: "Session in anderem Fenster aktiv", bundle: .main),
                    message: String(
                        localized: "Schließe das Hauptfenster, bevor du diese Session hier übernimmst.",
                        bundle: .main,
                    ),
                )
            }
            return false
        }
        return true
    }
}
