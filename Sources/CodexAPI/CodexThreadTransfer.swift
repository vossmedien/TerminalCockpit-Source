import Foundation

public enum CodexThreadGoalState: String, Codable, Sendable {
    case active
    case paused
    case blocked
    case usageLimited
    case budgetLimited
    case complete
}

public struct CodexThreadGoalSnapshot: Equatable, Sendable {
    public let objective: String
    public let state: CodexThreadGoalState
    public let tokenBudget: Int64?
    public let createdAt: Int64?

    public init(objective: String, state: CodexThreadGoalState, tokenBudget: Int64?, createdAt: Int64? = nil) {
        self.objective = objective
        self.state = state
        self.tokenBudget = tokenBudget
        self.createdAt = createdAt
    }
}

/// Rollout and transferable goal fields for the same thread in another Codex home.
/// Native goal identity and consumption counters are not part of this import contract.
public struct CodexThreadTransferPackage: Equatable, Sendable {
    public let threadID: String
    public let rolloutFile: URL
    public let relativeRolloutPath: String
    public let goal: CodexThreadGoalSnapshot?
    /// Explicit consent to create a target goal with new native identity and consumption counters.
    public let allowsNativeGoalRecreation: Bool

    public init(
        threadID: String, rolloutFile: URL, relativeRolloutPath: String, goal: CodexThreadGoalSnapshot?,
        allowsNativeGoalRecreation: Bool = false,
    ) {
        self.threadID = threadID
        self.rolloutFile = rolloutFile
        self.relativeRolloutPath = relativeRolloutPath
        self.goal = goal
        self.allowsNativeGoalRecreation = allowsNativeGoalRecreation
    }
}

public enum CodexThreadTransferError: Error, LocalizedError, Equatable, Sendable {
    case unavailable
    case rolloutOutsideHome
    case targetAlreadyHasDifferentThread
    case targetCannotReadThread
    case nativeGoalImportUnavailable

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            String(
                localized: "Diese Codex-Laufzeit kann Threads nicht in einen anderen Account übernehmen.",
                bundle: .main,
            )
        case .rolloutOutsideHome:
            String(
                localized: "Der Verlauf des Threads liegt nicht im Codex-Verzeichnis seines Accounts.",
                bundle: .main,
            )
        case .targetAlreadyHasDifferentThread:
            String(
                localized: "Der Ziel-Account besitzt bereits einen abweichenden Verlauf dieses Threads.",
                bundle: .main,
            )
        case .targetCannotReadThread:
            String(localized: "Der Ziel-Account konnte den übernommenen Thread nicht öffnen.", bundle: .main)
        case .nativeGoalImportUnavailable:
            String(
                localized: "Dieser Profil-Import erhält die bestehende Goal-ID und Verbrauchszähler nicht. ",
                bundle: .main,
            ) + String(localized: "Der Kontowechsel wurde nicht gestartet.", bundle: .main)
        }
    }
}
