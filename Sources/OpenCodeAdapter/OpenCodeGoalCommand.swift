import Foundation

public enum OpenCodeGoalCommand {
    /// How long the service may take to admit the command. The queued admission answers in well under a
    /// second; the deadline only bounds a hung service.
    public static let timeout: TimeInterval = 20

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
