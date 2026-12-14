import CockpitInboxFeature
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// `TerminalCockpitMemoryServer session-goal --session <Kachel-ID> --goal "…"`: queues a goal for one
/// tile of the running app, as `local-cli` (`RuntimeSwitchCommand.admitLocalCLI`). The app sets it
/// like a goal typed in the tile. `--clear` ends
/// the tile's native goal instead (Claude `/goal clear`, Codex goal complete) with a reason.
enum SessionGoalCommand {
    static let name = "session-goal"

    static let usage = """
    Usage:
      TerminalCockpitMemoryServer session-goal --session <Kachel-ID> --goal "<Zielbedingung>"
          [--wait <s>] [--request-id <UUID>] [--discard-draft ja]
      TerminalCockpitMemoryServer session-goal --session <Kachel-ID> --clear "<Begründung>"
          [--wait <s>] [--request-id <UUID>]
      TerminalCockpitMemoryServer session-goal --status <Auftrags-ID>
    \(RuntimeSwitchCommand.controlRule)
    Exit 0: Ergebnis liegt vor · 2: Aufruf ungültig · 3: wartet · 4: Originalausgang ungeklärt.
    """

    static func run(
        _ arguments: [String], inbox: DelegationInbox = RuntimeSwitchCommand.commandInbox,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Int32 {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            guard key.hasPrefix("--"), index + 1 < arguments.count else { return fail("Unerwartet: \(key)") }
            options[String(key.dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        let known = ["session", "goal", "clear", "wait", "status", "request-id", "discard-draft"]
        if let unknown = options.keys.first(where: { !known.contains($0) }) {
            return fail("Unbekannt: --\(unknown)")
        }
        if let id = options["status"] {
            return report(id, inbox: inbox)
        }
        // One ID for the draft and the admitted request (`RuntimeSwitchCommand.admitLocalCLI`).
        options["request-id"] = options["request-id"] ?? UUID().uuidString.lowercased()
        let request: SessionGoalRequest
        do {
            request = try RuntimeSwitchCommand.admitLocalCLI(inbox: inbox, environment: environment) {
                try makeRequest(options, origin: $0).get()
            }
        } catch {
            return fail(error.localizedDescription)
        }
        do {
            try inbox.submit(request)
        } catch {
            return fail("Auftrag nicht geschrieben: \(error.localizedDescription)")
        }
        print("Auftrag \(request.id) dauerhaft gespeichert; dieselbe ID behält ihren ursprünglichen Status.")
        RuntimeSwitchCommand.waitForResult(request.id, seconds: options["wait"].flatMap(Int.init) ?? 0, inbox: inbox)
        return report(request.id, inbox: inbox)
    }

    /// Shared with `cockpit_session_goal`, which maps its arguments onto these options.
    static func makeRequest(_ options: [String: String], origin: ControlOrigin)
        -> Result<SessionGoalRequest, RuntimeSwitchCommand.InvalidOptions> {
        guard let reference = options["session"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !reference.isEmpty else {
            return .failure(.init("--session fehlt"))
        }
        guard !RuntimeSwitchRequest.isScopeWord(reference) else {
            return .failure(.init("--session braucht genau eine Kachel-ID, keine Sammelauswahl"))
        }
        // The tile may be named as `cockpit_sessions` prints it: full ID or its short form. A full ID
        // is stored in the one lowercase form every lookup uses; a short one passes through and the
        // app resolves it against the open tiles (ambiguous or unknown is refused there).
        let session = UUID(uuidString: reference)?.uuidString.lowercased() ?? reference
        let reason = options["clear"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard options["goal"] == nil || reason == nil else {
            return .failure(.init("--goal und --clear schließen sich aus"))
        }
        guard let goal = (reason ?? options["goal"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !goal.isEmpty else {
            return .failure(.init(reason == nil ? "--goal fehlt" : "--clear braucht eine Begründung"))
        }
        let id: String
        if let value = options["request-id"] {
            guard let requestID = UUID(uuidString: value) else { return .failure(.init("--request-id braucht UUID")) }
            id = requestID.uuidString.lowercased()
        } else {
            id = UUID().uuidString.lowercased()
        }
        guard options["discard-draft"].map({ $0 == "ja" }) ?? true, reason == nil || options["discard-draft"] == nil
        else { return .failure(.init("--discard-draft erwartet ja und nur mit --goal")) }
        return .success(SessionGoalRequest(
            id: id, session: session, goal: goal, clear: reason == nil ? nil : true,
            discardDraft: options["discard-draft"] == nil ? nil : true, origin: origin,
        ))
    }

    private static func report(_ id: String, inbox: DelegationInbox) -> Int32 {
        guard let result = inbox.runtimeSwitchResult(for: id) else {
            print(inbox
                .isGoalWaiting(id) ? "Auftrag \(id) wartet auf die App." : "Kein Auftrag/Ergebnis \(id) bekannt.")
            return 3
        }
        if result.phase == .unknown || result.phase == .running {
            result.lines.forEach { print($0) }
            return 4
        }
        result.lines.forEach { print($0) }
        return result.applied == result.total ? 0 : 1
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(message)\n\(usage)\n".utf8))
        return 2
    }
}
