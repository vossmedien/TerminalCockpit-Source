import Foundation

/// A bounded independent Cockpit session, distinct from a native Codex child thread.
public struct OrchestrationIndependentWork: Codable, Equatable, Sendable {
    public var goal: String
    public var instruction: String
    public var sources: [String]
    public var contract: DelegationContract
    public var expectedReturn: String
    public var writes: Bool

    public init(
        goal: String, instruction: String, sources: [String], contract: DelegationContract,
        expectedReturn: String, writes: Bool,
    ) {
        self.goal = goal
        self.instruction = instruction
        self.sources = sources
        self.contract = contract
        self.expectedReturn = expectedReturn
        self.writes = writes
    }

    public var isValid: Bool {
        valid(goal, limit: 8000) && valid(instruction, limit: 16000)
            && valid(expectedReturn, limit: 2000) && lines(sources)
            && contract.missingFields.isEmpty && lines(contract.acceptanceCriteria)
            && lines(contract.ownedFiles) && lines(contract.nonGoals)
            && valid(contract.stopCondition, limit: 2000)
            && contract.checkBudget.map { valid($0, limit: 1000) } == true
            && contract.ownedFiles.allSatisfy { path in
                !path.hasPrefix("/") && !path.hasPrefix("~") && !path.contains("//")
                    && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
                    && path.rangeOfCharacter(from: CharacterSet(charactersIn: "\\*?[]{}")) == nil
            }
    }

    private func lines(_ values: [String]) -> Bool {
        !values.isEmpty && values.count <= 12 && values.allSatisfy { valid($0, limit: 1000) }
    }

    private func valid(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.count <= limit && value.utf8.count <= limit * 4 && !value.utf8.contains(0)
    }
}

/// Claimed before execution. IDs survive restart; a new assessment cannot mint a retry worker.
public struct OrchestrationIndependentWorkIntent: Codable, Equatable, Sendable {
    public let reviewKey: String
    public let handoffID: String
    public let packageIndex: Int
    public let work: OrchestrationIndependentWork
    /// This is the NEW worker's task ID, not the existing master task ID.
    public let ownerTaskID: OrchestrationTaskID
    public let workPackageID: OrchestrationWorkPackageID
    public var receipt: OrchestrationIndependentWorkReceipt?
    /// Parent-message delivery remains separate; unknown here is read-only reconciliation.
    public var state: State = .proposed

    public enum State: String, Codable, Sendable {
        case proposed, unknown, goalConfirmed, cancelled
    }

    public init(reviewKey: String, work: OrchestrationIndependentWork, packageIndex: Int = 0) {
        self.reviewKey = reviewKey
        self.packageIndex = packageIndex
        handoffID = "autonomous-" + reviewKey + "-" + String(packageIndex)
        self.work = work
        ownerTaskID = OrchestrationTaskID()
        workPackageID = OrchestrationWorkPackageID()
    }
}

/// Read-only native evidence. Initial input acceptance never implies an existing native Goal.
public struct OrchestrationIndependentWorkReceipt: Codable, Equatable, Sendable {
    public let nativeInstruction: NativeInstructionReceipt
    public let matchingGoalCreatedAt: Int64?
    public let matchingGoalStatus: String?

    public init(
        nativeInstruction: NativeInstructionReceipt, matchingGoalCreatedAt: Int64? = nil,
        matchingGoalStatus: String? = nil,
    ) {
        self.nativeInstruction = nativeInstruction
        self.matchingGoalCreatedAt = matchingGoalCreatedAt
        self.matchingGoalStatus = matchingGoalStatus
    }

    public var hasOwnGoal: Bool {
        matchingGoalCreatedAt != nil && matchingGoalStatus != nil
            && nativeInstruction.launchPlan != nil
            && nativeInstruction.launchState == .bound
            && [.accepted, .resultSubmitted, .verified].contains(nativeInstruction.phase)
            && nativeInstruction.observedThreadID != nil && nativeInstruction.nativeTurnID != nil
            && nativeInstruction.dispatchRuntimeRevision != nil
    }
}
