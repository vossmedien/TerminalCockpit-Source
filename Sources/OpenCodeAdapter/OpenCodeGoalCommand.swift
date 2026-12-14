import Foundation

/// Sets an OpenCode worker's native goal (K3, ADR 0039). OpenCode 2 exposes the goal plugin's own
/// `/goal` command through its documented command API
/// (`POST /api/session/{id}/command`, `name: goal`); the plugin turns that command into its
/// `create_goal` tool call, so the goal really exists in the plugin's state instead of only as prose
/// in the brief (review 5, blocker 4). The caller waits for the persisted state (`OpenCodeGoalState`)
/// before the worker counts as started.
///
/// Three properties are part of the contract (review 6, blocker 1; lab 19.11.2026):
/// * `delivery: "queue"` admits the command and returns immediately (`204`, no body). Without it the
///   plugin holds the HTTP response until the goal ends, so a bound goal blocked the start observation
///   forever.
/// * The command runs on the *worker session's* service, the one its tile's registry names; a private
///   server has no such session, so the command would be accepted and do nothing.
/// * It goes in-process (`OpenCodeServiceClient`): the objective is only in the request body, never in a
///   process argument list (`ps`, `pkill -f`) and never in a file. No process is started.
/// The request has a fixed deadline; an unanswered service never blocks a start.
public enum OpenCodeGoalCommand {
    /// How long the service may take to admit the command. The queued admission answers in well under a
    /// second; the deadline only bounds a hung service.
    public static let timeout: TimeInterval = 20

    /// The plugin's command template asks for `create_goal`, but a model does not reliably follow a
    /// command prompt that reads like data. The explicit instruction makes the first goal turn call
    /// the tool; the persisted objective is what the model derives from it (lab 1.11.2026: clean
    /// objective, status complete). Without it the model calls `get_goal`, sees null and never creates
    /// the goal.
    public static let createInstruction = "Rufe zuerst create_goal mit dieser Zielsetzung auf und arbeite sie ab: "

    /// The request body; nil for an empty objective.
    static func body(goal: String) -> Data? {
        let objective = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !objective.isEmpty else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: ["name": "goal", "text": createInstruction + objective, "delivery": "queue"],
            options: [.sortedKeys],
        )
    }

    /// Blocking; call it off the main thread. True when the tile's running service admitted the queued
    /// command. `executable` and `directory` are kept for the callers' signature; only `environment`
    /// locates the service.
    @discardableResult
    public static func set(
        goal: String, sessionID: String, executable _: URL, environment: [String: String], directory _: URL,
        timeout: TimeInterval = OpenCodeGoalCommand.timeout,
    ) -> Bool {
        set(goal: goal, sessionID: sessionID, environment: environment, timeout: timeout)
    }

    /// `protocols` replaces the URL loading for tests only. Only a 2xx answer counts: the queued
    /// admission answers `204`, an unknown command or session `404`, a wrong password `401` (lab
    /// 19.11.2026), the same split `opencode api` made with its exit status.
    static func set(
        goal: String, sessionID: String, environment: [String: String], timeout: TimeInterval,
        protocols: [AnyClass]? = nil,
    ) -> Bool {
        guard OpenCodeServiceClient.usableSessionID(sessionID), let body = body(goal: goal),
              let service = OpenCodeServiceClient.service(environment: environment)
        else { return false }
        let request = OpenCodeServiceClient.post(
            path: "api/session/\(sessionID)/command", body: body, service: service, timeout: timeout,
        )
        guard let answer = OpenCodeServiceClient.send(request, timeout: timeout, protocols: protocols)
        else { return false }
        return (200 ..< 300).contains(answer.status)
    }

    /// The start observation's command (K2, F2): only through the tile's own service that its registry
    /// names as running. A new server would run `SessionRestart` on the account's shared database,
    /// restart the running turns of every tile on it, and set a goal for a tile that no longer runs.
    /// False, without a command, when the service is not running or its status cannot be read.
    @discardableResult
    public static func setThroughRunningService(
        goal: String, sessionID: String, executable: URL, environment: [String: String], directory: URL,
        timeout: TimeInterval = OpenCodeGoalCommand.timeout,
    ) -> Bool {
        OpenCodeServiceCommand.readThroughService(
            executable: executable, environment: environment, directory: directory, mayStartService: false,
        ) {
            set(goal: goal, sessionID: sessionID, environment: environment, timeout: timeout)
        } ?? false
    }
}
