import CockpitInboxFeature
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import ReleaseChannelFeature

/// MCP surface of the release channel (ADR 0041). The caller's identity is the Cockpit session this
/// helper serves, the coordinator, or a declared external agent; it becomes the lease holder or the
/// queue entry's submitter. State changes happen in `ReleaseChannel`; Git runs through the adapter.
extension DelegationMCPServer {
    func releaseChannelOrUnknown(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        if name == LeadDecisionToolDefinitions.name {
            return try leadDecisionResult(arguments)
        }
        if name == HistorySearchToolDefinitions.name {
            return try historySearchResult(arguments)
        }
        guard let name, ReleaseChannelToolDefinitions.names.contains(name) else {
            return MCPStdio.text("Unbekanntes Cockpit-Werkzeug.", isError: true)
        }
        return try releaseChannelResult(name, arguments: arguments)
    }

    func releaseChannelResult(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        let store = try releaseStore(arguments)
        let actor = try releaseActor(arguments)
        switch name {
        case "cockpit_release_status":
            return try releaseReply(store, actor: actor, note: nil)
        case "cockpit_release_enqueue":
            return try releaseEnqueue(arguments, store: store, actor: actor)
        case "cockpit_release_dequeue":
            let entry = try requiredMessageText(arguments, "entry")
            try store.mutate { try ReleaseChannel.dequeue(&$0, entryID: entry, actor: actor, now: Date()) }
            return try releaseReply(store, actor: actor, note: "Eintrag \(entry) entfernt.")
        case "cockpit_release_lease":
            return try releaseLease(arguments, store: store, actor: actor)
        default:
            return try releaseCandidate(arguments, store: store, actor: actor)
        }
    }

    func releaseStore(_ arguments: [String: Any]) throws -> ReleaseChannelStore {
        let cwd = try requiredMessageText(arguments, "cwd")
        guard cwd.hasPrefix("/") else { throw DelegationToolError.invalid("cwd") }
        return try ReleaseChannelStore.locate(URL(fileURLWithPath: cwd, isDirectory: true))
    }

    /// The session this helper serves outranks any declared identity, so a session cannot pose as another.
    func releaseActor(_ arguments: [String: Any]) throws -> String {
        if let sessionID, !sessionID.isEmpty {
            guard arguments["external_agent_id"] == nil else { throw DelegationToolError.invalid("external_agent_id") }
            return "session:" + sessionID.lowercased()
        }
        if let coordinatorSourceID, !coordinatorSourceID.isEmpty {
            return "coordinator:" + coordinatorSourceID
        }
        guard let agent = arguments["external_agent_id"] as? String, ExternalDelegationReceipt.isValidAgentID(agent)
        else { throw DelegationToolError.missing("external_agent_id") }
        return "agent:" + agent
    }

    private func releaseEnqueue(_ arguments: [String: Any], store: ReleaseChannelStore, actor: String) throws
        -> [String: Any] {
        let branch = try requiredMessageText(arguments, "branch")
        let commit = try requiredMessageText(arguments, "commit")
        let evidence = (arguments["evidence"] as? [Any] ?? []).compactMap { ($0 as? String)?.trimmed }
            .filter { !$0.isEmpty }
        guard !evidence.isEmpty, evidence.count <= 20 else { throw DelegationToolError.invalid("evidence") }
        let assembler = releaseAssembler(store: store)
        let tip = try ReleaseAsync.wait { try await assembler.verifiedTip(branch: branch, commit: commit) }
        let owner = try requiredMessageText(arguments, "owner")
        let acceptedBy = try requiredMessageText(arguments, "accepted_by")
        let entry = ReleaseQueueEntry(
            id: UUID().uuidString, branch: branch, commit: tip, owner: owner, acceptedBy: acceptedBy,
            evidence: evidence, submittedBy: actor, enqueuedAt: Date(),
        )
        let stored = try store.mutate { try ReleaseChannel.enqueue(&$0, entry, now: Date()) }
        let queued = "\(branch) @ \(tip.prefix(12)) eingereiht (\(stored.id))."
        return try releaseReply(store, actor: actor, note: queued + releaseGateStart(store: store, entryID: stored.id))
    }

    /// With `gateCommand` the enqueue starts the Cockpit's own gate run at the queued commit and answers
    /// at once (TC#241). Its receipt comes only from that run, never from the caller's arguments.
    private func releaseGateStart(store: ReleaseChannelStore, entryID: String) -> String {
        guard (try? ReleaseChannelConfiguration.load(projectRoot: store.projectRoot))?.requiresGate == true else {
            return ""
        }
        guard let helper = executable.path,
              (try? ReleaseGateCommand.launch(helper: helper, store: store, entryID: entryID)) != nil else {
            _ = try? store.mutate { state in
                guard let entry = state.queue.first(where: { $0.id == entryID }) else { return }
                let attempt = ReleaseGateAttempt(
                    commit: entry.commit, outcome: .aborted, reason: "Gate nicht startbar",
                    startedAt: Date(), updatedAt: Date(),
                )
                try ReleaseChannel.recordGateAttempt(&state, entryID: entryID, attempt: attempt, now: Date())
            }
            return " Gate nicht startbar; der Eintrag bleibt ohne grünen Beleg, erneutes Einreihen startet ihn."
        }
        return " Gate läuft; Ergebnis über cockpit_release_status."
    }

    private func retryDueGatesIfNeeded(
        store: ReleaseChannelStore, configuration: ReleaseChannelConfiguration?, now: Date,
    ) {
        guard configuration?.requiresGate == true, let helper = executable.path, helper != "/usr/bin/true" else {
            return
        }
        let dueIDs: [String] = (try? store.mutate { state in
            var ids: [String] = []
            for index in state.queue.indices {
                let entry = state.queue[index]
                guard entry.status == .queued, entry.gate?.commit != entry.commit,
                      let attempt = entry.lastGateAttempt, attempt.commit == entry.commit else { continue }
                let infraDue = attempt.outcome == .infrastructure && !attempt.retryExhausted
                    && (attempt.nextRetryAt.map { $0 <= now } ?? true)
                let staleRunning = attempt.outcome == .running && !attempt.retryExhausted
                    && now.timeIntervalSince(attempt.updatedAt) > ReleaseGateCommand.timeLimit + 120
                guard infraDue || staleRunning else { continue }
                let nextCount = staleRunning ? attempt.retryCount + 1 : attempt.retryCount
                state.queue[index].lastGateAttempt = ReleaseGateAttempt(
                    commit: entry.commit, outcome: .running, exitStatus: nil,
                    reason: "Automatischer Gate-Neustart (\(nextCount)/\(ReleaseGateAttempt.maximumRetries))",
                    startedAt: now, updatedAt: now, retryCount: nextCount, nextRetryAt: nil, logPath: attempt.logPath,
                )
                ids.append(entry.id)
            }
            return ids
        }) ?? []
        for entryID in dueIDs {
            try? ReleaseGateCommand.launch(helper: helper, store: store, entryID: entryID)
        }
    }

    private func releaseLease(_ arguments: [String: Any], store: ReleaseChannelStore, actor: String) throws
        -> [String: Any] {
        let minutes = try ReleaseChannelConfiguration.load(projectRoot: store.projectRoot).leaseMinutes
        let action = try requiredMessageText(arguments, "action")
        let now = Date()
        let lease: ReleaseLease? = try store.mutate { state in
            switch action {
            case "acquire":
                let purpose = (arguments["purpose"] as? String)?.trimmed
                return try ReleaseChannel.acquire(&state, holder: actor, minutes: minutes, purpose: purpose, now: now)
            case "heartbeat":
                return try ReleaseChannel.heartbeat(&state, holder: actor, minutes: minutes, now: now)
            case "release":
                try ReleaseChannel.release(&state, holder: actor, now: now)
                return nil
            case "transfer":
                let successor = try Self.holderName(requiredMessageText(arguments, "to_holder"))
                _ = try ReleaseChannel.transfer(&state, holder: actor, to: successor, minutes: minutes, now: now)
                return nil
            default:
                throw DelegationToolError.invalid("action")
            }
        }
        let note = lease.map {
            "Release-Besitz bis \($0.expiresAt.ISO8601Format()). Token nur für eigene Builds: \($0.token) "
                + "(TERMINAL_COCKPIT_RELEASE_LEASE). Heartbeat vor Ablauf senden."
        } ?? "Lease-Aktion \(action) ausgeführt."
        return try releaseReply(store, actor: actor, note: note)
    }

    /// `to_holder` accepts `session:<uuid>`, `agent:<id>`, `coordinator:<id>` or a bare session UUID.
    static func holderName(_ value: String) throws -> String {
        if UUID(uuidString: value) != nil {
            return "session:" + value.lowercased()
        }
        let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["session", "agent", "coordinator"].contains(parts[0]),
              ExternalDelegationReceipt.isValidAgentID(parts[1]) || UUID(uuidString: parts[1]) != nil
        else { throw DelegationToolError.invalid("to_holder") }
        return parts[0] == "session" ? "session:" + parts[1].lowercased() : value
    }

    func releaseReply(_ store: ReleaseChannelStore, actor: String, note: String?) throws -> [String: Any] {
        let now = Date()
        let configuration = try? ReleaseChannelConfiguration.load(projectRoot: store.projectRoot)
        retryDueGatesIfNeeded(store: store, configuration: configuration, now: now)
        let state = try store.read()
        let channel = try ReleaseChannelStatus.redactedJSON(state, configuration: configuration)
        var structured: [String: Any] = [
            "project_root": store.projectRoot.path,
            "caller": actor,
            "caller_is_holder": state.activeLease(at: now)?.holder == actor,
            "lease_active": state.activeLease(at: now) != nil,
            "stale_memory_helpers": ReleaseChannelStatus.staleMemoryHelperCount(),
            "channel": channel,
            // A hanging build holder blocks the host slot; the status names it instead of leaving it
            // only on a waiting helper's stderr (review 6, point 9).
            "build_slot": HostBuildSlot.standard(label: "release-status").status(),
        ]
        if let note {
            structured["note"] = note
        }
        let data = try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys, .prettyPrinted])
        let text = (note.map { $0 + "\n\n" } ?? "") + (String(bytes: data, encoding: .utf8) ?? "")
        var reply = MCPStdio.text(text)
        reply["structuredContent"] = structured
        return reply
    }
}

extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Runs one async operation to completion on the helper's synchronous stdio thread. The helper's main
/// thread is not part of Swift's cooperative pool, so blocking it cannot starve the awaited work.
enum ReleaseAsync {
    private final class Box<T: Sendable>: @unchecked Sendable {
        var result: Result<T, Error>?
    }

    static func wait<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = try await .success(operation()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        guard let result = box.result else { throw DelegationToolError.invalid("async") }
        return try result.get()
    }
}
