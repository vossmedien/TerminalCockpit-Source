import CoreDomain
import SessionFeature

extension CockpitRootView {
    /// Historical migration callers share the transactional switch and its durable packet.
    func migrateClaudeSession(
        _ source: WorkspaceSession, accountID: AccountID, selection: SessionModelSelection,
        preview: RuntimeSwitchPreview? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws -> WorkspaceSession {
        try await switchTileToCodex(
            source,
            accountID: accountID,
            selection: selection,
            preview: preview,
            authorize: authorize,
        )
        guard let target = workspaceSessions.first(where: { $0.id == source.id }) else {
            throw RuntimeJournalError.bindingChanged
        }
        return target
    }
}
