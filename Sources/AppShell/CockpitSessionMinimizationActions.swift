import SwiftUI

extension CockpitRootView {
    func minimizeSessionTile(_ session: WorkspaceSession) {
        withAnimation(.smooth(duration: 0.2)) {
            CockpitMinimizedSessions.shared.minimize(session.id)
            if focusedSessionID == session.id.rawValue {
                dismissFocusedSession()
            }
        }
    }
}
