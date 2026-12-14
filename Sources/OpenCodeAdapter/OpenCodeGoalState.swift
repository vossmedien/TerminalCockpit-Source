import Foundation

/// Read-only projection of @prevalentware/opencode-goal-plugin 0.1.71's persisted goal.
/// Contract: https://github.com/prevalentWare/opencode-goal-plugin/blob/v0.1.71/src/state.ts
public struct OpenCodeGoalState: Decodable, Equatable, Sendable {
    public let sessionID: String
    public let objective: String
    public let status: String

    /// Reads only the requested native session in the account's isolated HOME. Archives, names
    /// and malformed/unrecognised entries cannot supply a goal for another session.
    public static func read(home: URL, sessionID: String, statePath: URL? = nil) -> Self? {
        guard sessionID.hasPrefix("ses_"), sessionID.count > 4 else { return nil }
        let file = statePath ?? home.appending(path: ".local/share/opencode-goal-plugin/goals.json")
        guard let data = try? Data(contentsOf: file),
              let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = state["version"] as? Int, (1 ... 3).contains(version),
              let goals = state["goals"] as? [String: Any],
              let entry = goals[sessionID] as? [String: Any],
              let encoded = try? JSONSerialization.data(withJSONObject: entry),
              let goal = try? JSONDecoder().decode(Self.self, from: encoded),
              goal.sessionID == sessionID,
              !goal.objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ["active", "paused", "budgetLimited", "usageLimited", "complete", "unmet", "cancelled"]
              .contains(goal.status)
        else { return nil }
        return goal
    }
}
