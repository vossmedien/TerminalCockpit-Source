import CoreDomain

/// Ignore activity timestamps; identity and inherited execution settings must still match.
struct RuntimeSwitchSourceBinding: Equatable, Sendable {
    let sessionID: SessionID
    let accountID: AccountID
    let historyAccountID: AccountID
    private(set) var threadID: String?
    let path: String
    let model: String
    let reasoning: String
    let permissions: SessionPermissionConfiguration
    let memory: MemoryPackConfiguration

    init(_ source: WorkspaceSession) {
        sessionID = source.id
        accountID = source.accountID
        historyAccountID = source.effectiveHistoryAccountID
        threadID = source.threadID
        path = source.path
        model = source.model
        reasoning = source.reasoning
        permissions = source.permissions
        memory = source.memory
    }

    /// The same original. A tile saved without a conversation gains one as it starts, and that is
    /// no other session: the restore of a closed lead tile cancelled itself on it (1.11.2026).
    func isOriginal(of candidate: WorkspaceSession) -> Bool {
        var current = Self(candidate)
        if threadID == nil {
            current.threadID = nil
        }
        return current == self
    }
}
