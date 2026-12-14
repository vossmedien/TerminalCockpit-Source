import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

/// A user's native pause receipt fences automatic recovery; it is not another goal runtime.
@MainActor
enum CockpitManualGoalPauses {
    struct Receipt: Codable, Equatable {
        let binding: SessionGoalBinding
        let createdAt: Int64
        let objective: String
        let tokenBudget: Int64?
        let heldAt: Date
        var confirmedAt: Date?

        func matches(_ goal: CodexThreadGoalSnapshot) -> Bool {
            goal.createdAt == createdAt && goal.objective == objective && goal.tokenBudget == tokenBudget
        }

        func shouldRelease(for goal: CodexThreadGoalSnapshot, readStartedAt: Date) -> Bool {
            // Reads already in flight before a pause cannot undo its later confirmation.
            guard goal.createdAt != nil, readStartedAt >= (confirmedAt ?? heldAt) else { return false }
            return !matches(goal) || goal.state == .complete || (confirmedAt != nil && goal.state == .active)
        }
    }

    static let key = "cockpit.native-goal.manual-pauses"

    /// The last decoded stored value: `holds` runs per tile and pass, the receipts change only on a pause
    /// (build 1909: JSON decoding in the housekeeping closures, TC#81 E5f). Equal bytes decode equally.
    private static var decoded: (data: Data, receipts: [String: Receipt])?

    static func receipts(defaults: UserDefaults = .cockpit) throws -> [String: Receipt] {
        guard let data = defaults.data(forKey: key) else {
            guard defaults.object(forKey: key) == nil else { throw SessionInputNotWanted() }
            return [:]
        }
        if let decoded, decoded.data == data {
            return decoded.receipts
        }
        let receipts = try JSONDecoder().decode([String: Receipt].self, from: data)
        decoded = (data, receipts)
        return receipts
    }

    static func hold(_ session: WorkspaceSession, goal: CodexThreadGoalSnapshot) throws {
        guard let createdAt = goal.createdAt else { throw SessionInputNotWanted() }
        var stored = try receipts()
        stored[session.id.rawValue.uuidString] = .init(
            binding: .init(session),
            createdAt: createdAt,
            objective: goal.objective,
            tokenBudget: goal.tokenBudget,
            heldAt: Date(),
        )
        try persist(stored)
        CockpitRunningSessionMemory.forgetActiveGoal(session.id.rawValue)
        CockpitRunningSessionMemory.forgetObservedActiveGoal(session.id.rawValue)
    }

    static func release(_ session: WorkspaceSession, goal: CodexThreadGoalSnapshot) throws {
        var stored = try receipts()
        guard let receipt = stored[session.id.rawValue.uuidString], receipt.binding.matches(session),
              receipt.matches(goal) else { return }
        stored[session.id.rawValue.uuidString] = nil
        try persist(stored)
    }

    static func confirm(_ session: WorkspaceSession, goal: CodexThreadGoalSnapshot) throws {
        var stored = try receipts()
        let key = session.id.rawValue.uuidString
        guard var receipt = stored[key], receipt.binding.matches(session), receipt.matches(goal) else {
            throw SessionInputNotWanted()
        }
        receipt.confirmedAt = Date()
        stored[key] = receipt
        try persist(stored)
    }

    static func reconcile(_ session: WorkspaceSession, goal: CodexThreadGoalSnapshot?, readStartedAt: Date) {
        guard let goal, var stored = try? receipts(), let receipt = stored[session.id.rawValue.uuidString],
              receipt.binding.matches(session) else { return }
        if receipt.shouldRelease(for: goal, readStartedAt: readStartedAt) {
            stored[session.id.rawValue.uuidString] = nil
            try? persist(stored)
        }
    }

    static func holds(_ session: WorkspaceSession) -> Bool {
        guard let stored = try? receipts() else { return true }
        return stored[session.id.rawValue.uuidString]?.binding.matches(session) == true
    }

    static func holds(_ context: OrchestrationSessionContext) -> Bool {
        let identity = context.identity
        guard let stored = try? receipts() else { return true }
        guard let receipt = stored[identity.sessionID.rawValue.uuidString] else { return false }
        let binding = receipt.binding
        return binding.accountID == identity.accountID && binding.projectID == identity.projectID
            && binding.threadID == identity.threadID
            && URL(fileURLWithPath: binding.path).path == context.workingDirectory.path
    }

    private static func persist(_ stored: [String: Receipt]) throws {
        let data = try JSONEncoder().encode(stored)
        UserDefaults.cockpit.set(data, forKey: key)
        guard UserDefaults.cockpit.synchronize(), try receipts() == stored else {
            throw NativeControlError(String(localized: "Zielpause konnte nicht gespeichert werden.", bundle: .main))
        }
    }
}
