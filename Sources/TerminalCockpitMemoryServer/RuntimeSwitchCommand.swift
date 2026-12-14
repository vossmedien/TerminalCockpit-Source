import CockpitInboxFeature
import Foundation
import ProjectFeature
import ReleaseChannelFeature
import SessionInsightFeature

/// `TerminalCockpitMemoryServer runtime-switch …`: queues a provider/model switch for the running
/// app and optionally waits for its result. The app performs the switch; this command only writes
/// the request and reads the result. Like every steering CLI it acts as the external operator
/// `local-cli` (`admitLocalCLI`).
enum RuntimeSwitchCommand {
    struct InvalidOptions: LocalizedError {
        let message: String

        var errorDescription: String? {
            message
        }

        init(_ message: String) {
            self.message = message
        }
    }

    static let name = "runtime-switch"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer runtime-switch --session <Kachel-ID|alle|leads|orchestrator>
          [--provider codex|claude|deepseek|antigravity] [--account <Account-UUID>] [--model <Modell-ID>]
          [--reasoning <Denkstufe>] [--fast on|off] [--wait <Sekunden>] [--request-id <UUID>]
          [--release-session-latch on]  (nur eine Kachel: deren eigene Stoppsperre vor dem Wechsel lösen)
      TerminalCockpitMemoryServer runtime-switch --session orchestrator --pause on|off
          (Koordinator pausieren oder fortsetzen wie die Pause-Taste der App; ohne weitere Änderung)
      TerminalCockpitMemoryServer runtime-switch --session alle --cancel on
          (laufende Sammelwechsel abbrechen; begonnene Kacheln enden auf ihrem Pfad)
      TerminalCockpitMemoryServer runtime-switch --status <Auftrags-ID>
    Fehlende Felder behalten den Wert jeder Session. Berechtigungen ändern sich hier nie.
    \(controlRule)
    Exit 0: Ergebnis liegt vor · 2: Aufruf ungültig · 3: wartet · 4: Originalausgang ungeklärt.
    """

    /// Use the same explicitly configured inbox as this helper's MCP entry point.
    static var commandInbox: DelegationInbox {
        guard let path = ProcessInfo.processInfo.environment[DelegationInbox.environmentKey], !path.isEmpty
        else { return .standard }
        return .init(directory: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// The usage line every steering CLI shows for `admitLocalCLI`.
    static let controlRule = "Steuert nur bei laufendem Cockpit mit „Externe Agenten dürfen Sessions steuern“ "
        + "und COCKPIT_CONTROL_TOKEN; sonst Exit 2 mit Code, nichts gespeichert."

    static func run(
        _ arguments: [String], inbox: DelegationInbox = commandInbox,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Int32 {
        switch parseOptions(arguments) {
        case let .failure(error): fail(error.message)
        case let .success(options): run(options: options, inbox: inbox, environment: environment)
        }
    }

    private static func run(options: [String: String], inbox: DelegationInbox, environment: [String: String]) -> Int32 {
        if let id = options["status"] {
            return report(id, inbox: inbox)
        }
        // One ID for the draft and the admitted request, or the signed binding would not match.
        var options = options
        options["request-id"] = options["request-id"] ?? UUID().uuidString.lowercased()
        do {
            let request = try admitLocalCLI(inbox: inbox, environment: environment) {
                try makeRequest(options, origin: $0).get()
            }
            return submit(request, wait: options["wait"], inbox: inbox)
        } catch {
            return fail(error.localizedDescription)
        }
    }

    /// The helper CLI steers as the external operator `ControlOrigin.localCLIAgentID`: only while the
    /// Cockpit runs, the user allows external control and `COCKPIT_CONTROL_TOKEN` holds the token
    /// (`SessionControlAuthority.admit`). `build` makes the request for an origin; a draft gives the
    /// binding, and only the admitted origin is written. A refusal throws its code, nothing is written.
    static func admitLocalCLI<Request: ControlledRequest>(
        inbox: DelegationInbox, environment: [String: String], build: (ControlOrigin) throws -> Request,
    ) throws -> Request {
        let binding = try build(.legacy).controlBinding
        let hints = SessionInsightHints(
            sessionID: nil, processAncestors: ProcessAncestry.ancestors(), accountID: nil, workingDirectory: nil,
        )
        let admission = try SessionControlAuthority.admit(
            binding, externalAgentID: ControlOrigin.localCLIAgentID, hints: hints,
            snapshot: SessionInsightStore(inbox: inbox).read(), environment: environment,
        )
        let request = try build(admission.origin)
        guard request.controlBinding == binding else { throw InvalidOptions("Auftrag nicht eindeutig") }
        return request
    }

    private static func parseOptions(_ arguments: [String]) -> Result<[String: String], InvalidOptions> {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            guard key.hasPrefix("--"), index + 1 < arguments.count else {
                return .failure(InvalidOptions("Unerwartet: \(key)"))
            }
            options[String(key.dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        let known: Set = [
            "session",
            "provider",
            "account",
            "model",
            "reasoning",
            "fast",
            "pause",
            "wait",
            "status",
            "request-id",
            "release-session-latch",
            "cancel",
        ]
        if let unknown = options.keys.first(where: { !known.contains($0) }) {
            return .failure(InvalidOptions("Unbekannt: --\(unknown)"))
        }
        return .success(options)
    }

    private static func changeRequest(
        _ options: [String: String], origin: ControlOrigin,
    ) -> Result<RuntimeSwitchRequest, InvalidOptions> {
        guard let session = options["session"], !session.isEmpty else {
            return .failure(InvalidOptions("--session fehlt"))
        }
        let fastMode: Bool?
        switch options["fast"]?.lowercased() {
        case nil: fastMode = nil
        case "on": fastMode = true
        case "off": fastMode = false
        default: return .failure(InvalidOptions("--fast erwartet on oder off"))
        }
        guard fastMode == nil || session == RuntimeSwitchRequest.coordinator
        else { return .failure(InvalidOptions("--fast ist nur für --session orchestrator erlaubt")) }
        let id: String
        if let value = options["request-id"] {
            guard let uuid = UUID(uuidString: value)
            else { return .failure(InvalidOptions("--request-id braucht UUID")) }
            id = uuid.uuidString.lowercased()
        } else {
            id = UUID().uuidString.lowercased()
        }
        guard let release = releaseOption(options, session: session) else {
            return .failure(InvalidOptions("--release-session-latch erwartet on/off und genau eine Kachel-ID"))
        }
        let request = RuntimeSwitchRequest(
            id: id, session: session, provider: options["provider"]?.lowercased(), account: options["account"],
            model: options["model"], reasoning: options["reasoning"], fastMode: fastMode,
            releaseSessionLatch: release ? true : nil, origin: origin,
        )
        guard request.provider != nil || request.account != nil || request.model != nil || request.reasoning != nil
            || request.fastMode != nil
        else {
            return .failure(InvalidOptions(
                "Nichts zu ändern: --provider, --account, --model, --reasoning oder --fast angeben",
            ))
        }
        return .success(request)
    }

    /// nil for an invalid value; a release needs one exact tile reference (full or short ID).
    private static func releaseOption(_ options: [String: String], session: String) -> Bool? {
        switch options["release-session-latch"]?.lowercased() {
        case nil, "off", "false": false
        case "on", "true": RuntimeSwitchRequest.isScopeWord(session) ? nil : true
        default: nil
        }
    }

    private static func submit(_ request: RuntimeSwitchRequest, wait: String?, inbox: DelegationInbox) -> Int32 {
        do {
            try inbox.submit(request)
        } catch {
            return fail("Auftrag nicht geschrieben: \(error.localizedDescription)")
        }
        print("Auftrag \(request.id) dauerhaft gespeichert; dieselbe ID behält ihren ursprünglichen Status.")
        waitForResult(request.id, seconds: wait.flatMap(Int.init) ?? 0, inbox: inbox)
        return report(request.id, inbox: inbox)
    }

    static func waitForResult(_ id: String, seconds: Int, inbox: DelegationInbox) {
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while Date() < deadline,
              inbox.runtimeSwitchResult(for: id).map({ $0.phase == .unknown || $0.phase == .running }) ?? true {
            Thread.sleep(forTimeInterval: min(2, max(0, deadline.timeIntervalSinceNow)))
        }
    }

    private static func report(_ id: String, inbox: DelegationInbox) -> Int32 {
        guard let result = inbox.runtimeSwitchResult(for: id) else {
            print(inbox.isWaiting(id) ? "Auftrag \(id) wartet auf die App." : "Kein Auftrag/Ergebnis \(id) bekannt.")
            return 3
        }
        if result.phase == .unknown || result.phase == .running {
            let fallback = "Auftrag \(id) läuft: wartet auf Turnende bzw. Ergebnis (\(result.applied)/\(result.total))."
            (result.lines.isEmpty ? [fallback] : result.lines).forEach { print($0) }
            return 4
        }
        let summary = outcomeSummary(for: result)
        let suffix = summary.reason.map { " – Grund: \($0)" } ?? ""
        print("Auftrag \(id): Wechsel \(summary.label) (\(result.applied) von \(result.total))\(suffix).")
        result.lines.forEach { print("  \($0)") }
        return 0
    }

    /// Maps a finished `RuntimeSwitchResult` onto an explicit caller verdict (`gegriffen` / `nicht gegriffen`)
    /// with a concrete reason whenever not every requested path applied (TC#249).
    static func outcomeSummary(for result: RuntimeSwitchResult) -> (effective: Bool, label: String, reason: String?) {
        if result.phase == nil, result.total > 0, result.applied == result.total {
            return (true, "gegriffen", nil)
        }
        let label = result.phase == nil && result.applied > 0 ? "teilweise gegriffen" : "nicht gegriffen"
        let detail = result.reason ?? failureSummary(from: result.lines) ?? "keine Kachel umgestellt"
        return (false, label, detail)
    }

    private static func failureSummary(from lines: [String]) -> String? {
        let ignored = [": Wechselpfad abgeschlossen.", ": Konfiguration gespeichert; bleibt gestoppt."]
        let details = lines.filter { line in
            !line.hasPrefix("Ergebnis: Wechsel ") && !ignored.contains(where: line.hasSuffix)
        }
        return details.isEmpty ? nil : details.joined(separator: "; ")
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}

extension RuntimeSwitchCommand {
    /// Shared with `cockpit_runtime_switch`, which maps its arguments onto these options.
    static func makeRequest(
        _ options: [String: String], origin: ControlOrigin,
    ) -> Result<RuntimeSwitchRequest, InvalidOptions> {
        cancelRequest(options, origin: origin) ?? pauseRequest(options, origin: origin)
            ?? changeRequest(options, origin: origin)
    }

    /// `--cancel on` ends the running batches (TC#152); nil while the option is absent or off. A cancel
    /// names no change and takes the scope that may start such a batch.
    private static func cancelRequest(
        _ options: [String: String], origin: ControlOrigin,
    ) -> Result<RuntimeSwitchRequest, InvalidOptions>? {
        switch options["cancel"]?.lowercased() {
        case nil, "off", "false": return nil
        case "on", "true": break
        default: return .failure(InvalidOptions("--cancel erwartet on oder off"))
        }
        let changes = ["provider", "account", "model", "reasoning", "fast", "pause", "release-session-latch"]
        guard options["session"]?.lowercased() == RuntimeSwitchRequest.allSessions,
              changes.allSatisfy({ options[$0] == nil })
        else { return .failure(InvalidOptions("--cancel nur mit --session alle und ohne weitere Änderung")) }
        let id = options["request-id"].map { UUID(uuidString: $0) } ?? UUID()
        guard let id else { return .failure(InvalidOptions("--request-id braucht UUID")) }
        return .success(RuntimeSwitchRequest(
            id: id.uuidString.lowercased(), session: RuntimeSwitchRequest.allSessions, provider: nil, account: nil,
            model: nil, reasoning: nil, cancel: true, origin: origin,
        ))
    }
}

private extension RuntimeSwitchCommand {
    /// `--pause on|off` pauses or resumes the coordinator like the app's pause button (TC#156); nil while
    /// the option is absent. It names the coordinator alone and no other change.
    static func pauseRequest(
        _ options: [String: String], origin: ControlOrigin,
    ) -> Result<RuntimeSwitchRequest, InvalidOptions>? {
        let pauses: Bool
        switch options["pause"]?.lowercased() {
        case nil: return nil
        case "on", "true": pauses = true
        case "off", "false": pauses = false
        default: return .failure(InvalidOptions("--pause erwartet on oder off"))
        }
        let changes = ["provider", "account", "model", "reasoning", "fast", "release-session-latch"]
        guard options["session"] == RuntimeSwitchRequest.coordinator, changes.allSatisfy({ options[$0] == nil })
        else {
            return .failure(InvalidOptions("--pause nur mit --session orchestrator und ohne weitere Änderung"))
        }
        let id = options["request-id"].map { UUID(uuidString: $0) } ?? UUID()
        guard let id else { return .failure(InvalidOptions("--request-id braucht UUID")) }
        return .success(RuntimeSwitchRequest(
            id: id.uuidString.lowercased(), session: RuntimeSwitchRequest.coordinator, provider: nil, account: nil,
            model: nil,
            reasoning: nil, pausesCoordinator: pauses, origin: origin,
        ))
    }
}
