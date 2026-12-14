import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func requestPermissionSwitch(for session: WorkspaceSession) {
        guard let reference = modelSwitchReference(for: session) else {
            showSessionErrorMessage(
                String(
                    localized: "Die Thread-ID dieser Session fehlt. Berechtigungen können nicht gewechselt werden.",
                    bundle: .main,
                ),
            )
            return
        }
        pendingPermissionSelection = PendingPermissionSelection(session: session, reference: reference)
    }

    func applyPermissionSelection(
        _ request: PendingPermissionSelection,
        permissions: SessionPermissionConfiguration,
        turnPolicy: SessionHandoffTurnPolicy,
    ) {
        pendingPermissionSelection = nil
        Task {
            do {
                try await applySessionPermissionSwitch(
                    request.session, to: permissions, policy: turnPolicy,
                )
                projectNotice = ProjectNotice(
                    title: String(localized: "Berechtigungen angewendet", bundle: .main),
                    message: String(
                        localized: """
                        Neue Turns verwenden \(permissions.sandboxMode.title) \
                        und „\(permissions.approvalPolicy.title)“.
                        """,
                        bundle: .main,
                    ),
                )
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }
}
