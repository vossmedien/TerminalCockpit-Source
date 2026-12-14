import Foundation

extension DelegationMCPServer {
    /// A helper can explicitly name the native source only when it has the complete group. The app,
    /// not the helper, remains the authority that checks the group against the live ProjectLeadBinding.
    func nativeSource(
        _ arguments: [String: Any], externalAgent: String?,
    ) throws -> (sessionID: String?, accountID: String?, threadID: String?, isExplicit: Bool) {
        let session = nonEmpty(arguments["source_session_id"])
        let account = nonEmpty(arguments["source_account_id"])
        let thread = nonEmpty(arguments["source_thread_id"])
        guard session != nil || account != nil || thread != nil else {
            return (sessionID, accountID, nil, false)
        }
        if externalAgent != nil {
            try requireExternalSource(session: session, account: account, thread: thread)
            return (sessionID, accountID, nil, false)
        }
        guard let session else { throw DelegationToolError.missing("source_session_id") }
        guard let thread else { throw DelegationToolError.missing("source_thread_id") }
        guard let account = account ?? accountID else { throw DelegationToolError.missing("source_account_id") }
        try requireOwnSource(session: session, account: account)
        return (session, account, thread, true)
    }

    /// An external agent's thread is a declared identity, as for the orchestrator tools; it binds
    /// nothing here. Only a tile's own fields are refused, and the refusal names the field.
    private func requireExternalSource(session: String?, account: String?, thread: String?) throws {
        guard session == nil else { throw DelegationToolError.invalid("source_session_id") }
        guard account == nil else { throw DelegationToolError.invalid("source_account_id") }
        if let thread {
            try requireExternalSourceThread(thread)
        }
    }

    private func requireOwnSource(session: String, account: String) throws {
        guard UUID(uuidString: session) != nil else { throw DelegationToolError.invalid("source_session_id") }
        guard UUID(uuidString: account) != nil else { throw DelegationToolError.invalid("source_account_id") }
        if let sessionID, sessionID.caseInsensitiveCompare(session) != .orderedSame {
            throw DelegationToolError.invalid("source_session_id")
        }
        if let accountID, accountID.caseInsensitiveCompare(account) != .orderedSame {
            throw DelegationToolError.invalid("source_account_id")
        }
    }
}
