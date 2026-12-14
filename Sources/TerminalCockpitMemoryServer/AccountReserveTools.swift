import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

/// `cockpit_accounts` lists accounts with alias, provider, reserve and last known quota from the
/// app's published snapshot; `cockpit_account_reserve` sets one account's work reserve. Setting is an
/// operator action like `cockpit_project_stop_release`: only an external agent while the user allows
/// external control. Cockpit sessions, leads and the coordinator may read but never set.
extension DelegationMCPServer {
    func accountReserve(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        guard case let .externalOperator(agent) = try controlAuthority(arguments) else {
            throw SessionControlRefusal.managedCaller
        }
        let id = try controlRequestID(arguments)
        if statusOnly {
            return try runtimeControlResult(id, waiting: inbox.isAccountReserveWaiting(id))
        }
        let account = try requiredMessageText(arguments, "account")
        guard account.utf8.count <= 200 else { throw DelegationToolError.invalid("account") }
        // An unknown account gets the same ground as cockpit_delegate (TC#28), before anything is queued.
        _ = try unrefusedAccount(account, provider: nil)
        let percent = try Self.reservePercent(arguments["percent"])
        let request = AccountReserveRequest(id: id, account: account, percent: percent, agent: agent)
        try inbox.submit(request)
        return try runtimeControlResult(request.id, waiting: inbox.isAccountReserveWaiting(request.id))
    }

    /// A JSON integer 0…100; booleans and fractions are refused, never rounded.
    static func reservePercent(_ value: Any?) throws -> Int {
        guard let value, CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID(),
              let percent = value as? Int, AccountReserveRequest.percentRange.contains(percent)
        else { throw DelegationToolError.invalid("percent") }
        return percent
    }

    /// Read-only; refuses only when the app has not published accounts recently.
    func accounts(_: [String: Any]) throws -> [String: Any] {
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() != .appGone else {
            throw SessionControlRefusal.cockpitNotRunning
        }
        guard let accounts = snapshot.accounts else {
            return MCPStdio.text("Diese Cockpit-Version veröffentlicht noch keine Accounts.", isError: true)
        }
        let info = accountInfoRows()
        let rows: [[String: Any]] = accounts.map { entry in
            var row: [String: Any] = [
                "id": entry.id, "alias": entry.alias, "provider": entry.provider,
                "reserve_percent": entry.reservePercent ?? 0, "reserve_holds": entry.reserveHolds,
            ]
            row["remaining_percent"] = entry.remainingPercent
            row["usable"] = entry.unusableReason == nil
            row["unusable_reason"] = entry.unusableReason
            row["plan"] = entry.plan
            row["login_expires_at"] = entry.loginExpiresAt?.ISO8601Format()
            row["next_reset_at"] = entry.nextResetAt?.ISO8601Format()
            row["subscription_ends_at"] = entry.subscriptionEndsAt?.ISO8601Format()
            row["model_windows"] = entry.modelWindows.map { windows in
                windows.map { window -> [String: Any] in
                    var item: [String: Any] = ["model": window.model, "remaining_percent": window.remainingPercent]
                    item["resets_at"] = window.resetsAt?.ISO8601Format()
                    return item
                }
            }
            row["info"] = info[entry.id.lowercased()]
            return row
        }
        let structured: [String: Any] = ["accounts": rows, "written_at": snapshot.writtenAt.ISO8601Format()]
        let data = try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys])
        var reply = MCPStdio.text(String(bytes: data, encoding: .utf8) ?? "")
        reply["structuredContent"] = structured
        return reply
    }
}

enum AccountReserveToolDefinitions {
    static var tools: [[String: Any]] {
        [accounts, reserve(status: false), reserve(status: true)]
    }

    private static var accounts: [String: Any] {
        [
            "name": "cockpit_accounts",
            "description": "Cockpit accounts: id, alias, provider, reserve_percent (0 = off), remaining_percent "
                + "(lowest last reported quota window), reserve_holds (blocks automatic work), model_windows "
                + "(model, remaining_percent, resets_at per model), usable/unusable_reason (no credit), plan, "
                + "login_expires_at, next_reset_at, subscription_ends_at (set by hand), info (plan, auth, cost). "
                + "Unknown values are absent. Read-only.",
            "inputSchema": DelegationToolDefinitions.schema(properties: [
                "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
                "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
            ], required: []),
        ]
    }

    private static func reserve(status: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "request_id": ["type": "string", "format": "uuid", "description": "New UUID; unchanged on retries"],
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
        ]
        var required = ["request_id", "cwd", "external_agent_id"]
        if !status {
            properties["account"] = [
                "type": "string", "minLength": 1, "maxLength": 200,
                "description": "Account ID or its exact alias (see cockpit_accounts)",
            ]
            properties["percent"] = [
                "type": "integer", "minimum": 0, "maximum": 100,
                "description": "Share of the quota kept back for the user; 0 switches the reserve off",
            ]
            required += ["account", "percent"]
        }
        return [
            "name": status ? "cockpit_account_reserve_status" : "cockpit_account_reserve",
            "description": status
                ? "Reads an account reserve receipt: queued, done (applied/total, lines with old → new) or unknown."
                : "Sets one account's work reserve like the account settings do. At or below it the account "
                + "takes no automatic work. Only an external agent while the user allows \"Externe Agenten "
                + "dürfen Sessions steuern\"; Cockpit sessions, leads and the coordinator may only read "
                + "(cockpit_accounts). The app checks it again and logs old → new with the agent.",
            "inputSchema": DelegationToolDefinitions.schema(properties: properties, required: required),
        ]
    }
}

/// The shared ground for an account a tool parameter names (cockpit_delegate, cockpit_runtime_switch,
/// cockpit_account_reserve; TC#28).
extension DelegationMCPServer {
    /// The reference unchanged, or an `AccountRefusal` naming what does not fit and why, thrown before
    /// a receipt, a queued request or a worktree can appear for work that cannot start.
    func unrefusedAccount(_ reference: String?, provider: String?) throws -> String? {
        if let reference, let refusal = namedAccountRefusal(reference, provider: provider) {
            throw AccountRefusal(errorDescription: refusal)
        }
        return reference
    }

    /// A named account is used exactly as asked (tool contract, TC#28). An account the app's published list
    /// does not know by full ID or exact alias is refused as unknown, naming a single likely match (ID
    /// prefix or similar alias) without ever resolving it; an account of another provider is refused with
    /// its provider. Quota and reserve stay with the app's routing; a collision, a name the app resolves
    /// by its own documented rule, or a missing or stale list keeps the app's own resolution.
    func namedAccountRefusal(_ reference: String, provider: String?) -> String? {
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let accounts = snapshot.accounts else { return nil }
        let name = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.appResolvesOwnShorthand(name, accounts: accounts) else { return nil }
        let matches = accounts.filter {
            $0.id.caseInsensitiveCompare(name) == .orderedSame
                || $0.alias.caseInsensitiveCompare(name) == .orderedSame
        }
        guard matches.count <= 1 else { return nil }
        guard let account = matches.first else { return Self.unknownAccountRefusal(name, accounts: accounts) }
        if let provider, provider.caseInsensitiveCompare(account.provider) != .orderedSame {
            return "Konto „\(account.alias)“ (\(account.id)) gehört zum Anbieter \(account.provider), angefragt "
                + "war \(provider): Anbieter passt nicht, nichts abgegeben. Ein \(provider)-Konto nennen oder "
                + "das Feld leer lassen."
        }
        return nil
    }

    /// Shorthands the app already resolves itself: `claude`/`claude code` for the single Claude account
    /// (claudeControlAccount) and OpenCode's short ID or legacy alias (OpenCodeAccountStore).
    private static func appResolvesOwnShorthand(_ name: String, accounts: [AccountInsightEntry]) -> Bool {
        let lower = name.lowercased()
        if ["claude", "claude code"].contains(lower) {
            return true
        }
        let openCode = accounts.filter { $0.provider == "opencode" }
        if !openCode.isEmpty, lower == "opencode free" {
            return true
        }
        guard lower.count >= 8, lower.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return false }
        return openCode.contains { $0.id.lowercased().hasPrefix(lower) }
    }

    /// The ground for a name no account carries; the suggestion appears only when exactly one account fits.
    static func unknownAccountRefusal(_ name: String, accounts: [AccountInsightEntry]) -> String {
        let candidates = accounts.filter { accountResembles($0, name) }
        guard candidates.count == 1, let match = candidates.first else {
            return "Konto „\(name)“ unbekannt, nichts abgegeben. Volle UUID oder exakten Alias aus "
                + "cockpit_accounts nennen."
        }
        return "Konto „\(name)“ unbekannt; meintest du „\(match.alias)“ (\(match.id))? Nichts abgegeben; "
            + "volle UUID oder exakten Alias nennen."
    }

    /// An ID prefix of at least four characters, or an alias that contains the name, is contained in
    /// it, or differs by at most two letters.
    private static func accountResembles(_ account: AccountInsightEntry, _ name: String) -> Bool {
        let name = name.lowercased()
        let alias = account.alias.lowercased()
        if name.count >= 4, account.id.lowercased().hasPrefix(name) {
            return true
        }
        guard name.count >= 3, alias.count >= 3 else { return false }
        return alias.contains(name) || name.contains(alias) || editDistance(alias, name) <= 2
    }

    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let lhs = Array(lhs), rhs = Array(rhs)
        var row = Array(0 ... rhs.count)
        for (leftIndex, left) in lhs.enumerated() {
            var previous = row[0]
            row[0] = leftIndex + 1
            for (rightIndex, right) in rhs.enumerated() {
                let substitution = previous + (left == right ? 0 : 1)
                previous = row[rightIndex + 1]
                row[rightIndex + 1] = min(substitution, row[rightIndex] + 1, row[rightIndex + 1] + 1)
            }
        }
        return row[rhs.count]
    }
}

/// A refusal whose text already names the account and the ground; nothing was handed over.
struct AccountRefusal: LocalizedError {
    let errorDescription: String?
}
