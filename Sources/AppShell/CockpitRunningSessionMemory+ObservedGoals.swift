import CodexAPI
import CoreDomain
import Foundation

extension CockpitRunningSessionMemory {
    /// A fresh native read binds recovery even when the app cannot run its termination hook.
    /// The next read removes a pause, completion or changed goal; a manual pause removes it immediately.
    static let observedGoalBindingsKey = "cockpit.restore.observed-goal-bindings"

    static func goalAuthorizations(_ defaults: UserDefaults) -> [String: GoalResumeAuthorization]? {
        guard let data = defaults.data(forKey: goalBindingsKey) else {
            return defaults.object(forKey: goalBindingsKey) == nil ? [:] : nil
        }
        return try? JSONDecoder().decode([String: GoalResumeAuthorization].self, from: data)
    }

    static func observedGoalAuthorizations(_ defaults: UserDefaults) -> [String: GoalResumeAuthorization]? {
        guard let data = defaults.data(forKey: observedGoalBindingsKey) else {
            return defaults.object(forKey: observedGoalBindingsKey) == nil ? [:] : nil
        }
        return try? JSONDecoder().decode([String: GoalResumeAuthorization].self, from: data)
    }

    static func recordObservedGoalAuthorizations(
        _ observations: [CockpitNativeGoalObservation.Observation],
        running: Set<SessionID>, held: Set<SessionID>, defaults: UserDefaults = .cockpit,
    ) {
        guard var bindings = observedGoalAuthorizations(defaults) else { return }
        for observation in observations {
            let id = observation.reference.sessionID
            let key = id.rawValue.uuidString
            guard running.contains(id), !held.contains(id),
                  let goal = observation.goal,
                  let authorization = GoalResumeAuthorization(
                      observation: observation, allowBlocked: goal.state == .blocked,
                  ) else {
                bindings[key] = nil
                continue
            }
            bindings[key] = authorization
        }
        // Sorted keys keep equal bindings byte-identical: every changed byte made cfprefsd rewrite the
        // whole preferences file (1691: 4 MB about every 10 s for unchanged bindings).
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(bindings), data != defaults.data(forKey: observedGoalBindingsKey)
        else { return }
        defaults.set(data, forKey: observedGoalBindingsKey)
        _ = defaults.synchronize()
    }
}
