import Foundation

public enum OrchestrationStateValidationError: Error, Equatable, Sendable {
    case invalidRevision(Int)
    case invalidLimit(name: String, value: Int)
    case duplicateTaskID(OrchestrationTaskID)
    case duplicateWorkPackageID(OrchestrationWorkPackageID)
    case invalidWorkPackage(OrchestrationWorkPackageID)
    case workPackageLimitExceeded(count: Int, limit: Int)
    case duplicateActionID(UUID)
    case unresolvedJournalExceedsLimit(unresolvedCount: Int, limit: Int)
    case snapshotExceedsLimit(taskID: OrchestrationTaskID, itemCount: Int, limit: Int)
}

public struct OrchestrationState: Codable, Equatable, Sendable {
    public var revision: Int
    public var settings: OrchestrationSettings
    public var tasks: [OrchestrationTask]
    public var workPackages: [OrchestrationWorkPackage]
    public var journal: [OrchestrationDecision]
    public var tokensUsed: Int?
    public var orchestratorThreadUsage: [String: Int]
    /// Missing in states saved before the coordinator chat existed.
    public var chat: [OrchestrationChatMessage]?
    /// Every coordinator call with its model and tokens, newest last.
    public var calls: [OrchestratorCallRecord]?
    /// The provider's cumulative token breakdown per coordinator thread, to compute each call's share.
    public var orchestratorThreadBreakdown: [String: TokenUsage]?
    /// Ordered direct-user project work. Nil retains documents written before project campaigns.
    public var projectLeadCampaigns: [ProjectLeadCampaign]?
    /// Settled packages moved out of `workPackages` (TC#132), oldest first. Nil in states without any.
    public var archivedWorkPackages: [OrchestrationWorkPackage]?

    public init(
        revision: Int = 0,
        settings: OrchestrationSettings = .init(),
        tasks: [OrchestrationTask] = [],
        workPackages: [OrchestrationWorkPackage] = [],
        journal: [OrchestrationDecision] = [],
        tokensUsed: Int? = nil,
        orchestratorThreadUsage: [String: Int] = [:],
        chat: [OrchestrationChatMessage]? = nil,
        projectLeadCampaigns: [ProjectLeadCampaign]? = nil,
        archivedWorkPackages: [OrchestrationWorkPackage]? = nil,
    ) {
        self.revision = revision
        self.settings = settings
        self.tasks = tasks
        self.workPackages = workPackages
        self.journal = journal
        self.tokensUsed = tokensUsed
        self.orchestratorThreadUsage = orchestratorThreadUsage
        self.chat = chat
        self.projectLeadCampaigns = projectLeadCampaigns
        self.archivedWorkPackages = archivedWorkPackages
    }

    /// Returns a state suitable for persistence while retaining every unresolved delivery.
    /// Finished history is compacted first, so restarts and closed work cannot exhaust the limits.
    public func bounded(
        maxJournalEntries: Int? = nil,
        maxSnapshotItems: Int? = nil,
    ) throws -> OrchestrationState {
        var copy = self
        copy.compactHistoryInPlace()
        copy.archiveSettledWorkPackagesInPlace()
        try copy.boundJournalInPlace(
            maxJournalEntries: maxJournalEntries, maxSnapshotItems: maxSnapshotItems,
        )
        return copy
    }

    private mutating func boundJournalInPlace(maxJournalEntries: Int?, maxSnapshotItems: Int?) throws {
        guard revision >= 0 else {
            throw OrchestrationStateValidationError.invalidRevision(revision)
        }
        let journalLimit = maxJournalEntries ?? settings.policy.maximumDecisionEntries
        let snapshotLimit = maxSnapshotItems ?? settings.policy.maximumSnapshotItems
        guard journalLimit >= 0 else {
            throw OrchestrationStateValidationError.invalidLimit(
                name: "maximumDecisionEntries",
                value: journalLimit,
            )
        }
        guard snapshotLimit >= 0 else {
            throw OrchestrationStateValidationError.invalidLimit(
                name: "maximumSnapshotItems",
                value: snapshotLimit,
            )
        }
        try validateUniqueIdentities()
        try validateWorkPackages(maximumCount: Self.maximumWorkPackages, maximumItems: snapshotLimit)
        try validateSnapshotLimits(snapshotLimit)
        try trimJournalInPlace(limit: journalLimit, byteBudget: Self.resolvedJournalByteBudget)
    }

    private mutating func trimJournalInPlace(limit: Int, byteBudget: Int) throws {
        var resolved: [OrchestrationDecision] = []
        for decision in journal where decision.isResolvedForRetention {
            resolved.append(decision)
        }
        let unresolvedCount = journal.count - resolved.count
        guard unresolvedCount <= limit else {
            throw OrchestrationStateValidationError.unresolvedJournalExceedsLimit(
                unresolvedCount: unresolvedCount,
                limit: limit,
            )
        }
        let dropped = Self.droppedResolvedActionIDs(
            resolved, capacity: limit - unresolvedCount, byteBudget: byteBudget,
        )
        if !dropped.isEmpty {
            journal.removeAll { dropped.contains($0.actionID) }
        }
    }

    private static func droppedResolvedActionIDs(
        _ resolved: [OrchestrationDecision], capacity: Int, byteBudget: Int,
    ) -> Set<UUID> {
        guard !resolved.isEmpty else { return [] }
        guard capacity > 0 else { return Set(resolved.map(\.actionID)) }
        let sorted = resolved.sorted(by: isNewer)
        var dropped = Set(sorted.dropFirst(capacity).map(\.actionID))
        let encoder = JSONEncoder()
        var used = 0
        for decision in sorted.prefix(capacity) {
            let size = (try? encoder.encode(decision).count) ?? byteBudget
            if used + size > byteBudget {
                dropped.insert(decision.actionID)
            } else {
                used += size
            }
        }
        return dropped
    }
}

extension OrchestrationState {
    private enum CodingKeys: String, CodingKey {
        case revision, settings, tasks, workPackages, journal, tokensUsed, orchestratorThreadUsage, chat
        case calls, orchestratorThreadBreakdown, projectLeadCampaigns, archivedWorkPackages
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(Int.self, forKey: .revision)
        settings = try values.decode(OrchestrationSettings.self, forKey: .settings)
        tasks = try values.decode([OrchestrationTask].self, forKey: .tasks)
        workPackages = try values.decodeIfPresent([OrchestrationWorkPackage].self, forKey: .workPackages) ?? []
        journal = try values.decode([OrchestrationDecision].self, forKey: .journal)
        tokensUsed = try values.decodeIfPresent(Int.self, forKey: .tokensUsed)
        orchestratorThreadUsage = try values.decodeIfPresent(
            [String: Int].self, forKey: .orchestratorThreadUsage,
        ) ?? [:]
        chat = try values.decodeIfPresent([OrchestrationChatMessage].self, forKey: .chat)
        calls = try values.decodeIfPresent([OrchestratorCallRecord].self, forKey: .calls)
        orchestratorThreadBreakdown = try values.decodeIfPresent(
            [String: TokenUsage].self, forKey: .orchestratorThreadBreakdown,
        )
        projectLeadCampaigns = try values.decodeIfPresent([ProjectLeadCampaign].self, forKey: .projectLeadCampaigns)
        archivedWorkPackages = try values.decodeIfPresent(
            [OrchestrationWorkPackage].self, forKey: .archivedWorkPackages,
        )
    }
}

private extension OrchestrationState {
    func validateUniqueIdentities() throws {
        var taskIDs = Set<OrchestrationTaskID>()
        for task in tasks where !taskIDs.insert(task.id).inserted {
            throw OrchestrationStateValidationError.duplicateTaskID(task.id)
        }

        var actionIDs = Set<UUID>()
        for decision in journal where !actionIDs.insert(decision.actionID).inserted {
            throw OrchestrationStateValidationError.duplicateActionID(decision.actionID)
        }
    }

    func validateWorkPackages(maximumCount: Int, maximumItems: Int) throws {
        guard workPackages.count <= maximumCount else {
            throw OrchestrationStateValidationError.workPackageLimitExceeded(
                count: workPackages.count, limit: maximumCount,
            )
        }
        let parents = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        var ids = Set<OrchestrationWorkPackageID>()
        var activeExecutions = Set<String>()
        for package in workPackages {
            guard ids.insert(package.id).inserted else {
                throw OrchestrationStateValidationError.duplicateWorkPackageID(package.id)
            }
            guard let parent = parents[package.parentTaskID],
                  package.ownerIsValid(for: parent),
                  package.revision >= 0, !package.title.isEmpty, package.title.count <= 240,
                  package.expectedReturn.count <= 2000,
                  package.sourceReferences.count + package.writeBoundaries.count
                  + package.dependencies.count + package.acceptanceCriteria.count
                  + package.evidence.count + package.executions.count <= maximumItems,
                  package.executions.count <= 16,
                  package.executions.allSatisfy({
                      $0.accountID == package.owner.accountID && $0.parentThreadID == package.owner.threadID
                  })
            else { throw OrchestrationStateValidationError.invalidWorkPackage(package.id) }
            try validateResultPackage(package)
            if let active = package.activeExecutionThreadID {
                let key = package.owner.accountID.rawValue.uuidString + ":" + active
                guard package.executions.contains(where: { $0.threadID == active }),
                      activeExecutions.insert(key).inserted
                else { throw OrchestrationStateValidationError.invalidWorkPackage(package.id) }
            }
        }
        try validateWorkPackageDependencies()
        try validateAcyclicWorkPackages()
    }

    func validateWorkPackageDependencies() throws {
        let idsByParent = Dictionary(grouping: workPackages, by: \.parentTaskID)
            .mapValues { Set($0.map(\.id)) }
        for package in workPackages {
            let related = idsByParent[package.parentTaskID] ?? []
            guard !package.dependencies.contains(package.id),
                  package.dependencies.allSatisfy(related.contains),
                  Set(package.dependencies).count == package.dependencies.count
            else { throw OrchestrationStateValidationError.invalidWorkPackage(package.id) }
        }
    }

    func validateResultPackage(_ package: OrchestrationWorkPackage) throws {
        guard let result = package.resultPackage else { return }
        try result.validate()
        // A later account/thread handoff keeps the original result's historical provenance.
        guard result.source.workPackageID == package.id,
              result.source.workPackageRevision <= package.revision else {
            throw OrchestrationStateValidationError.invalidWorkPackage(package.id)
        }
    }

    func validateAcyclicWorkPackages() throws {
        let byID = Dictionary(uniqueKeysWithValues: workPackages.map { ($0.id, $0) })
        var visiting = Set<OrchestrationWorkPackageID>()
        var visited = Set<OrchestrationWorkPackageID>()
        func visit(_ id: OrchestrationWorkPackageID) throws {
            if visited.contains(id) {
                return
            }
            guard visiting.insert(id).inserted else {
                throw OrchestrationStateValidationError.invalidWorkPackage(id)
            }
            for dependency in byID[id]?.dependencies ?? [] {
                try visit(dependency)
            }
            visiting.remove(id)
            visited.insert(id)
        }
        for package in workPackages {
            try visit(package.id)
        }
    }

    func validateSnapshotLimits(_ limit: Int) throws {
        for task in tasks {
            try task.workflow?.validate()
            let snapshot = task.snapshot
            let count = task.projectReferences.count
                + task.involvedSessions.count
                + snapshot.completionCriteria.count
                + snapshot.dependencies.count
                + snapshot.evidence.count
                + (snapshot.subagents?.items.count ?? 0)
            guard count <= limit else {
                throw OrchestrationStateValidationError.snapshotExceedsLimit(
                    taskID: task.id,
                    itemCount: count,
                    limit: limit,
                )
            }
        }
    }

    static func isNewer(_ lhs: OrchestrationDecision, _ rhs: OrchestrationDecision) -> Bool {
        if lhs.updatedAt == rhs.updatedAt {
            return lhs.actionID.uuidString > rhs.actionID.uuidString
        }
        return lhs.updatedAt > rhs.updatedAt
    }
}
