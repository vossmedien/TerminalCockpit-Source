import CoreDomain
import TerminalSwiftTermAdapter

extension CockpitSessionReopenControl {
    /// A dead remote frontend has no safe local fallback. Its original managed task must still
    /// name this exact persisted Cockpit session before a replacement backend can be launched.
    static func matchesAuthoritativeManagedRemoteBinding(
        _ session: WorkspaceSession, identity: OrchestrationSessionIdentity?,
    ) -> Bool {
        guard let identity, let thread = session.threadID,
              identity.sessionID == session.id,
              identity.projectID == session.projectID,
              identity.accountID == session.accountID,
              identity.threadID == thread,
              !identity.runtimeIdentifier.isEmpty,
              identity.runtimeIdentifier != "unconnected",
              !identity.runtimeIdentifier.hasPrefix("codex-cli-"),
              let reference = session.persistedReference
        else { return false }
        return reference.id == session.id
            && reference.projectID == session.projectID
            && reference.accountID == session.accountID
            && reference.effectiveHistoryAccountID == session.effectiveHistoryAccountID
            && reference.threadID == thread
            && SessionWorkingDirectoryPath.canonicalURL(reference.workingDirectory ?? "").path
            == SessionWorkingDirectoryPath.canonicalURL(session.path).path
    }
}
