import CoreDomain
import Foundation

extension CockpitRootView {
    /// An iPhone message to one stopped tile counts as the click on that tile (`reopenStoppedSession`):
    /// it lifts only this session's stop, never a project or global stop. Without it the guarded
    /// restore skipped the stopped tile and the phone only saw "konnte nicht wieder geöffnet werden".
    /// The pending descriptor also clears an earlier restore failure, so only this attempt's reason shows.
    func prepareCompanionRestore(_ session: WorkspaceSession) throws {
        // Install the pending descriptor before release, so a renderer cannot replay the former launch.
        let pending = session.awaitingRestoration()
        guard let runtime = runtimeStore.materialize(pending) else {
            throw NativeControlError(Self.companionReopenFailed)
        }
        if scopeStopped(session) {
            do { try Self.releaseCompanionStop(session.id, project: session.projectID, latch: .shared) }
            catch { runtime.updateDescriptor(session); throw error }
        }
        replaceWorkspaceSession(pending)
    }

    static func releaseCompanionStop(
        _ session: SessionID, project: ProjectID, latch: CockpitScopeStopLatch,
    ) throws {
        do { try latch.releaseSession(session, project: project) }
        catch { throw NativeControlError(companionScopeStopped) }
    }

    /// The restore's own reason when it recorded one; the generic text only when it gave none.
    func companionReopenFailure(_ id: SessionID) -> String {
        guard let failure = workspaceSessions.first(where: { $0.id == id })?.restorationFailure else {
            return Self.companionReopenFailed
        }
        return Self.companionReopenFailed + " " + failure.message
    }

    static var companionScopeStopped: String {
        String(
            localized: "Session oder Projekt ist am Mac gestoppt. Nachricht nicht gesendet; bitte dort fortsetzen.",
            bundle: .main,
        )
    }
}
