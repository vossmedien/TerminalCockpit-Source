import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func orchestratorMessage(_ arguments: [String: Any]) throws -> [String: Any] {
        let store = OrchestratorMessageInbox(inbox: inbox)
        let caller = try storedOrchestratorCaller(arguments)
        let request = try OrchestratorMessageRequest(
            id: requiredMessageText(arguments, "request_id"), caller: caller,
            message: requiredMessageText(arguments, "message", trim: false),
        )
        do {
            let existing = try store.status(id: request.id, caller: caller)
            guard request.isRetry(of: existing.request) else { throw OrchestratorMessageError.conflict }
            return try orchestratorReceipt(existing)
        } catch OrchestratorMessageError.notFound {
            // A new admission needs a live consumer; an identical retry only reads its receipt.
        }
        // Only cockpit_note may admit the envelope routed to guarded peer delivery.
        guard !request.message.hasPrefix(ExternalSessionNote.prefix) else {
            throw NSError(domain: "CockpitMessage", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "RESERVED_NOTE_ENVELOPE: cockpit_note verwenden; keine Aufnahme.",
            ])
        }
        if caller.sessionID.hasPrefix(OrchestratorMessageCaller.externalPrefix) {
            try requireExternalSourceThread(caller.threadID)
            // Managed sources keep their restart queue; an external one is only admitted by a running app.
            _ = try requireCurrentInsightSnapshot()
        }
        guard try orchestratorCaller(arguments, store: store, accountID: caller.accountID) == caller else {
            throw OrchestratorMessageError.unavailable
        }
        if !caller.isManaged {
            _ = try requireExternalAgent(caller, arguments: arguments, steering: false)
        }
        return try orchestratorReceipt(store.submit(request))
    }

    /// A user-authorized task through a confirmed external operator. Unlike agent information it may
    /// execute actions; it is only admitted with an explicit authorization flag and the user's
    /// external-control setting, and the lead/orchestrator keeps its own acceptance.
    func orchestratorTask(_ arguments: [String: Any]) throws -> [String: Any] {
        guard arguments["user_authorized"] as? Bool == true else {
            throw OrchestratorMessageError.invalid("user_authorized")
        }
        let store = OrchestratorMessageInbox(inbox: inbox)
        let caller = try externalTaskCaller(arguments)
        let request = try OrchestratorMessageRequest(
            id: requiredMessageText(arguments, "request_id"), caller: caller,
            message: requiredMessageText(arguments, "message", trim: false), kind: .userTask,
        )
        do {
            let existing = try store.status(id: request.id, caller: caller)
            guard request.isRetry(of: existing.request) else { throw OrchestratorMessageError.conflict }
            return try orchestratorReceipt(existing)
        } catch OrchestratorMessageError.notFound {
            // A new admission needs the live consumer; an identical retry only reads its receipt.
        }
        guard !request.message.hasPrefix(ExternalSessionNote.prefix) else {
            throw NSError(domain: "CockpitMessage", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "RESERVED_NOTE_ENVELOPE: cockpit_note verwenden; keine Aufnahme.",
            ])
        }
        _ = try requireExternalAgent(caller, arguments: arguments, steering: true)
        return try orchestratorReceipt(store.submit(request))
    }

    /// The external operator's declared identity, without borrowing a tile's `source_session_id`.
    private func externalTaskCaller(_ arguments: [String: Any]) throws -> OrchestratorMessageCaller {
        let agent = try requiredMessageText(arguments, "external_agent_id")
        guard ExternalDelegationReceipt.isValidAgentID(agent) else {
            throw OrchestratorMessageError.invalid("external_agent_id")
        }
        let thread = try requiredMessageText(arguments, "source_thread_id")
        try requireExternalSourceThread(thread)
        let cwd = try requiredMessageText(arguments, "cwd")
        _ = try requireCurrentInsightSnapshot()
        guard cwd.hasPrefix("/") else { throw SessionInsightToolError.cockpitNotRunning }
        return try .init(
            accountID: messageCallerAccount(external: true),
            sessionID: OrchestratorMessageCaller.externalPrefix + agent,
            threadID: thread,
            cwd: URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path,
        )
    }

    /// The app's `externalCaller` drops an external source thread its shared rule rejects; refuse it before
    /// admission instead of answering `queued` for a message that can only fail later.
    /// Managed sources are bound to their snapshot thread instead and keep that check.
    func requireExternalSourceThread(_ thread: String) throws {
        guard !OrchestratorMessageCaller.isValidExternalThreadID(thread) else { return }
        throw NSError(domain: "CockpitMessage", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "INVALID_SOURCE_THREAD_ID: source_thread_id muss die native Thread-UUID "
                + "sein (Format xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx); keine Aufnahme.",
        ])
    }

    /// The one admission check for a declared external identity: its helper runs outside every
    /// tile and the app (a tile's helper never borrows `external_agent_id`). Information needs only
    /// that; `steering` (task, project creation) also needs "Externe Agenten dürfen Sessions steuern" and
    /// the control token, from `control_token` or the helper's COCKPIT_CONTROL_TOKEN; it is never echoed.
    func requireExternalAgent(
        _ caller: OrchestratorMessageCaller, arguments: [String: Any], steering: Bool,
    ) throws -> SessionInsightSnapshot {
        guard let agent = caller.externalAgentID else { throw OrchestratorMessageError.invalid("external_agent_id") }
        let snapshot = try requireCurrentInsightSnapshot()
        let hints = hints(arguments)
        if steering {
            _ = try SessionControlAuthority.resolve(
                externalAgentID: agent, hints: hints, snapshot: snapshot,
                controlToken: arguments["control_token"] as? String,
            )
        } else {
            try SessionControlAuthority.requireExternalCaller(agentID: agent, hints: hints, snapshot: snapshot)
        }
        return snapshot
    }

    /// This reader owns UUID receipts only. A legacy ID reveals no native outcome or permission to resend.
    func orchestratorStatus(_ arguments: [String: Any]) throws -> [String: Any] {
        let store = OrchestratorMessageInbox(inbox: inbox)
        let id = try requiredMessageText(arguments, "request_id")
        let caller = try storedOrchestratorCaller(arguments)
        if id.count == 8, id.allSatisfy({ "0123456789abcdefABCDEF".contains($0) }) {
            throw NSError(domain: "CockpitMessage", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "LEGACY_NOTE_STATUS_UNAVAILABLE: Für achtstellige Altnotizkennungen kann "
                    + "dieser Statusreader den nativen Ausgang nicht belegen. Daraus keinen fehlenden Versand "
                    + "oder Anlass für eine erneute Zustellung ableiten.",
            ])
        }
        return try orchestratorReceipt(store.status(id: id, caller: caller))
    }

    /// Status remains readable after the app or the source tile closes; admission still needs freshness.
    func storedOrchestratorCaller(_ arguments: [String: Any]) throws -> OrchestratorMessageCaller {
        let account = try messageCallerAccount(external: arguments["external_agent_id"] != nil)
        let cwd = try requiredMessageText(arguments, "cwd")
        guard cwd.hasPrefix("/") else { throw OrchestratorMessageError.invalid("cwd") }
        return try .init(
            accountID: account, sessionID: messageSourceID(arguments),
            threadID: requiredMessageText(arguments, "source_thread_id"),
            cwd: URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path,
        )
    }

    /// One account binding for intake and status. A helper outside every tile may lack
    /// TERMINAL_COCKPIT_ACCOUNT_ID; an external caller then uses the orchestrator account the app last
    /// published, and without any published snapshot the Cockpit is not running. Its receipts follow
    /// agent, thread and folder (`ownsReceipt`), so an orchestrator account switch does not hide them.
    private func messageCallerAccount(external: Bool) throws -> String {
        if let accountID, !accountID.isEmpty {
            return accountID
        }
        guard external else { throw HelperBindingError.accountMissing }
        let snapshot = try requireRunningInsightSnapshot()
        guard let account = snapshot.orchestratorAccountID, !account.isEmpty else {
            throw HelperBindingError.accountMissing
        }
        return account
    }

    /// `accountID` is the caller's resolved account: the helper's own, or an external caller's fallback.
    private func orchestratorCaller(
        _ arguments: [String: Any], store: OrchestratorMessageInbox, accountID: String,
    ) throws -> OrchestratorMessageCaller {
        let snapshot = SessionInsightStore(inbox: inbox).read()
        if let snapshot, snapshot.freshness() == .current,
           snapshot.orchestratorMessagingVersion == 1, snapshot.orchestratorThreadID?.isEmpty != false {
            throw NSError(domain: "CockpitMessage", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "ORCHESTRATOR_THREAD_NOT_LOADED: kein nativer Zielthread; nichts gestartet.",
            ])
        }
        let current = try? store.caller(
            accountID: accountID, sessionID: messageSourceID(arguments),
            threadID: requiredMessageText(arguments, "source_thread_id"),
            cwd: requiredMessageText(arguments, "cwd"),
        )
        if let current {
            if current.isManaged {
                guard let snapshot, snapshot.freshness() == .current,
                      let source = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
                      source.matchesNativeSource(current) else { throw OrchestratorMessageError.unavailable }
            }
            return current
        }
        guard let snapshot, snapshot.freshness() == .appGone else {
            throw OrchestratorMessageError.unavailable
        }
        let pending = try store.restartPendingCaller(
            accountID: accountID, sessionID: messageSourceID(arguments),
            threadID: requiredMessageText(arguments, "source_thread_id"),
            cwd: requiredMessageText(arguments, "cwd"),
        )
        let sourceHints = hints(arguments)
        guard pending.isManaged,
              sourceHints.sessionID?.lowercased() == pending.sessionID,
              let source = SessionInsightCaller.resolve(sourceHints, in: snapshot.sessions),
              source.matchesNativeSource(pending) else { throw OrchestratorMessageError.unavailable }
        return pending
    }

    private func messageSourceID(_ arguments: [String: Any]) throws -> String {
        let managed = arguments["source_session_id"] != nil
        let external = arguments["external_agent_id"] != nil
        guard managed != external else { throw OrchestratorMessageError.invalid("source") }
        if managed {
            return try requiredMessageText(arguments, "source_session_id")
        }
        return try OrchestratorMessageCaller.externalPrefix + requiredMessageText(arguments, "external_agent_id")
    }

    func requiredMessageText(
        _ arguments: [String: Any], _ key: String, trim: Bool = true,
    ) throws -> String {
        guard let value = arguments[key] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw OrchestratorMessageError.invalid(key) }
        return trim ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value
    }

    func orchestratorReceipt(_ receipt: OrchestratorMessageReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(receipt)
        let structured = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return [
            "content": [["type": "text", "text": String(data: data, encoding: .utf8) ?? ""]],
            "structuredContent": structured, "isError": false,
        ]
    }
}
