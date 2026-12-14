import CoreDomain
import Foundation

extension OrchestrationPrompt {
    struct PromptLookup {
        let state: OrchestrationState
        let snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot]
        let directChat: Bool
        let directChatTaskIDs: Set<OrchestrationTaskID>
        let modelOptions: [AccountID: [String]]
        let delegationSuggestions: [OrchestrationTaskID: DecisionDelegationRecommendation]
        let sessionContexts: [OrchestrationSessionIdentity: OrchestrationSessionContext]
        let tasksByID: [OrchestrationTaskID: OrchestrationTask]
        let selectedSessions: Set<OrchestrationSessionIdentity>
        let decisionsByTaskID: [OrchestrationTaskID: [OrchestrationDecision]]
        let relatedPackagesByTaskID: [OrchestrationTaskID: [OrchestrationWorkPackage]]

        init(
            state: OrchestrationState,
            snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot] = [:],
            directChat: Bool = false,
            directChatTaskIDs: Set<OrchestrationTaskID> = [],
            modelOptions: [AccountID: [String]] = [:],
            delegationSuggestions: [OrchestrationTaskID: DecisionDelegationRecommendation] = [:],
            sessionContexts: [OrchestrationSessionIdentity: OrchestrationSessionContext] = [:],
        ) {
            self.state = state
            self.snapshots = snapshots
            self.directChat = directChat
            self.directChatTaskIDs = directChatTaskIDs
            self.modelOptions = modelOptions
            self.delegationSuggestions = delegationSuggestions
            self.sessionContexts = sessionContexts
            tasksByID = Dictionary(state.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            selectedSessions = Set(state.settings.selectedSessions)
            if directChat {
                decisionsByTaskID = [:]
                relatedPackagesByTaskID = [:]
            } else {
                decisionsByTaskID = Dictionary(grouping: state.journal, by: \.taskID)
                relatedPackagesByTaskID = OrchestrationWorkPackageAcceptance.groupRelatedPackages(
                    in: state.workPackages, decisions: state.journal,
                )
            }
        }
    }

    /// Compact wire representation; all five identity bindings remain exact and in this fixed order.
    struct InvolvedSession: Encodable {
        let identity: OrchestrationSessionIdentity

        init(_ identity: OrchestrationSessionIdentity) {
            self.identity = identity
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(identity.runtimeIdentifier)
            try values.encode(identity.accountID.rawValue.uuidString)
            try values.encode(identity.sessionID.rawValue.uuidString)
            try values.encode(identity.projectID.rawValue.uuidString)
            try values.encode(identity.threadID)
        }
    }

    struct TaskContext: Encodable {
        let identity: OrchestrationSessionIdentity
        let sourceReference: String
        let sourceRevision: String?
        let projectReferences: [String]
        let involvedSessions: [InvolvedSession]
        let stateRevision: Int
        let runtimeRevision: String
        let capturedAt: Date
        let isFresh: Bool
        let configuredModel: OrchestrationModelSelection?
        let configuredProvider: String?
        let registeredWorkingDirectory: String?
        let registeredPermissions: SessionPermissionConfiguration?
        let dependencies: [DependencyContext]
        let instructionSources: [String]
        let nativeGoalUsage: OrchestrationNativeGoalUsage?
        /// When the user last wrote to the session themself; compared with `decisionRaisedAt`.
        let lastUserTurnAt: Date?
        let previousAssessment: PreviousAssessment

        init(
            task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot, state: OrchestrationState,
            sessionContext: OrchestrationSessionContext? = nil,
        ) {
            self.init(task: task, snapshot: snapshot, lookup: .init(state: state), sessionContext: sessionContext)
        }

        init(
            task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot, lookup: PromptLookup,
            sessionContext: OrchestrationSessionContext? = nil,
        ) {
            identity = snapshot.identity
            sourceReference = String(task.source.reference.prefix(2000))
            sourceRevision = task.source.revision
            projectReferences = task.projectReferences.prefix(12).map { String($0.prefix(1000)) }
            involvedSessions = task.involvedSessions.suffix(12).map(InvolvedSession.init)
            stateRevision = task.snapshot.revision
            runtimeRevision = snapshot.revision
            capturedAt = snapshot.capturedAt
            isFresh = task.snapshot.isFresh
            configuredModel = snapshot.configuredModel
            configuredProvider = snapshot.configuredProvider.map { String($0.prefix(128)) }
            let registered = sessionContext.flatMap {
                $0.identity == snapshot.identity && task.responsibleSession == snapshot.identity ? $0 : nil
            }
            registeredWorkingDirectory = registered?.workingDirectory.path
            registeredPermissions = registered?.permissions
            dependencies = task.snapshot.dependencies.prefix(12).map { DependencyContext(id: $0, lookup: lookup) }
            instructionSources = snapshot.instructionSources.prefix(12).map { String($0.prefix(1000)) }
            nativeGoalUsage = snapshot.nativeGoalUsage
            lastUserTurnAt = [task.snapshot.lastUserTurnAt, snapshot.lastUserTurnAt].compactMap(\.self).max()
            previousAssessment = PreviousAssessment(task.snapshot)
        }
    }

    struct DependencyContext: Encodable {
        let taskID: OrchestrationTaskID
        let goal: String?
        let status: OrchestrationTaskStatus?
        let isFresh: Bool
        let capturedAt: Date?

        init(id: OrchestrationTaskID, state: OrchestrationState) {
            self.init(id: id, lookup: .init(state: state))
        }

        init(id: OrchestrationTaskID, lookup: PromptLookup) {
            taskID = id
            let candidate = lookup.tasksByID[id]
            let task = candidate.flatMap { task in
                task.responsibleSession.map { lookup.selectedSessions.contains($0) } == true ? task : nil
            }
            goal = task.map { String($0.source.goal.prefix(1000)) }
            status = task?.snapshot.status
            isFresh = task?.snapshot.isFresh ?? false
            capturedAt = task?.snapshot.capturedAt
        }
    }

    struct PreviousAssessment: Encodable {
        let status: OrchestrationTaskStatus
        let step: String?
        let blocker: OrchestrationBlocker?
        /// When the recorded decision was raised; nil without one.
        let decisionRaisedAt: Date?
        let evidence: [OrchestrationEvidenceReference]

        init(_ snapshot: OrchestrationTaskSnapshot) {
            status = snapshot.status
            step = snapshot.currentStep.map { String($0.prefix(1000)) }
            blocker = snapshot.blocker
            decisionRaisedAt = snapshot.decisionStatusRaisedAt
                ?? (snapshot.blocker?.kind == .userDecision ? snapshot.blocker?.observedAt : nil)
            evidence = snapshot.evidence.prefix(4).map {
                .init(
                    reference: String($0.reference.prefix(1000)),
                    summary: $0.summary.map { String($0.prefix(600)) },
                    recordedAt: $0.recordedAt,
                )
            }
        }
    }
}
