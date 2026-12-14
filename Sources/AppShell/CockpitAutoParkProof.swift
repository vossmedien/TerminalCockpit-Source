import CockpitInboxFeature
import CodexAPI
import CoreDomain
import CryptoKit
import Foundation
import ReleaseChannelFeature

/// Public native Goal identity; restoration never sets a Goal or resets its consumption.
struct CockpitAutoParkGoal: Codable, Equatable, Sendable {
    let createdAt: Int64
    let objectiveDigest: String
    let tokenBudget: Int64?

    init?(_ goal: CodexThreadGoalSnapshot?) {
        guard let goal, let createdAt = goal.createdAt,
              ![.paused, .budgetLimited, .complete].contains(goal.state) else { return nil }
        self.createdAt = createdAt
        objectiveDigest = Self.digest(goal.objective)
        tokenBudget = goal.tokenBudget
    }

    func matches(_ goal: CodexThreadGoalSnapshot?) -> Bool {
        guard let goal, ![.paused, .budgetLimited, .complete].contains(goal.state) else { return false }
        return Self(goal) == self
    }

    private static func digest(_ objective: String) -> String {
        SHA256.hash(data: Data(objective.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Only the inactivity caller creates this provenance. Legacy latches have no such evidence.
struct CockpitAutoParkProof: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case parking, parked, restoring, restored, revoked }

    struct Owner: Codable, Equatable, Sendable {
        let requestID: String
        let payloadDigest: String
    }

    struct Process: Codable, Equatable, Sendable {
        let pid: Int32
        let birth: Date
    }

    let generation: UUID
    let binding: SessionGoalBinding
    let historyAccountID: AccountID
    let model: String
    let reasoning: String
    let permissions: SessionPermissionConfiguration
    let memory: MemoryPackConfiguration
    let computerUsePolicy: ComputerUseSessionPolicy
    let goal: CockpitAutoParkGoal?
    let parkedAt: Date
    var phase: Phase = .parking
    var owner: Owner?
    var process: Process?

    init(session: WorkspaceSession, goal: CodexThreadGoalSnapshot?, now: Date = Date()) {
        generation = UUID()
        binding = SessionGoalBinding(session)
        historyAccountID = session.effectiveHistoryAccountID
        model = session.model; reasoning = session.reasoning
        permissions = session.permissions; memory = session.memory
        computerUsePolicy = session.computerUsePolicy
        self.goal = CockpitAutoParkGoal(goal)
        parkedAt = now
    }

    func matches(_ session: WorkspaceSession) -> Bool {
        binding.matches(session) && historyAccountID == session.effectiveHistoryAccountID
            && model == session.model && reasoning == session.reasoning
            && permissions == session.permissions && memory == session.memory
            && computerUsePolicy == session.computerUsePolicy
    }
}

extension CockpitScopeStopLatch.State {
    mutating func revokeAutoParks(sessions: Set<SessionID>, project: ProjectID?) {
        for (id, var proof) in autoParks ?? [:]
            where sessions.contains(id) || (project != nil && proof.binding.projectID == project) {
            proof.phase = .revoked
            autoParks?[id] = proof
        }
    }

    mutating func retainUnfinishedAutoParkLocks() {
        for (id, proof) in autoParks ?? [:] where proof.phase == .restoring {
            sessions.insert(id)
        }
    }
}
