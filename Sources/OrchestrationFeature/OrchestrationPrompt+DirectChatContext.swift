import CoreDomain

extension OrchestrationPrompt {
    static func taskInput(_ task: OrchestrationTask, lookup: PromptLookup) -> TaskInput? {
        guard let snapshot = lookup.snapshots[task.id] else { return nil }
        let directChat = lookup.directChat
        let isExplicit = lookup.directChatTaskIDs.contains(task.id)
        if directChat, !isExplicit, !hasOpenMatter(task, snapshot: snapshot) {
            return compactInput(task, snapshot: snapshot)
        }
        let relatedPackages = directChat ? [] : (lookup.relatedPackagesByTaskID[task.id] ?? [])
        let taskDecisions = directChat ? [] : (lookup.decisionsByTaskID[task.id] ?? [])
        return TaskInput(
            taskID: task.id.rawValue, accountID: snapshot.identity.accountID.rawValue.uuidString,
            goal: String(task.source.goal.prefix(directChat && !isExplicit ? 240 : .max)),
            nativeGoalCreatedAt: task.source.nativeGoalCreatedAt,
            goalSource: task.source.kind.rawValue, goalStatus: snapshot.goalStatus,
            completionCriteria: Array(task.snapshot.completionCriteria.prefix(directChat && !isExplicit ? 1 : 12)).map {
                String($0.prefix(directChat && !isExplicit ? 240 : .max))
            },
            runtimeStatus: snapshot.status,
            messages: Array(snapshot.recentMessages.suffix(directChat ? 1 : 6)).map {
                String($0.prefix(directChat && !isExplicit ? 160 : 1600))
            },
            subagents: directChat ? nil : snapshot.subagents.map {
                .init(items: Array($0.items.prefix(16)), hasMore: $0.hasMore || $0.items.count > 16)
            },
            workPackages: relatedPackages.prefix(12).map(WorkPackageContext.init),
            packageAcceptance: directChat ? nil : .reported(
                for: task.id, relatedPackages: relatedPackages, taskDecisions: taskDecisions,
            ),
            modelStrategy: task.modelStrategy.kind.rawValue,
            availableModels: task.modelStrategy.kind == .automatic
                ? lookup.modelOptions[snapshot.identity.accountID] : nil,
            acceptedActions: acceptedActions(in: taskDecisions, directChat: directChat),
            context: taskContext(task, snapshot: snapshot, lookup: lookup),
            jevDelegationSuggestion: directChat ? nil : lookup.delegationSuggestions[task.id],
        )
    }

    /// Goal states after which a session works on nothing until someone resumes it.
    static let restingGoalStatuses: Set = ["complete", "paused", "budgetLimited", "usageLimited", "cancelled"]

    /// Whether a task gives the coordinator something to look at: a question, a running turn, or a change
    /// since its last judgement (`assessedRevision`), unless its goal has ended or it sleeps. A full
    /// assessment sends only such tasks (the refresh's changed set); a chat turn sends the rest compactly.
    static func hasOpenMatter(_ task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot) -> Bool {
        if OrchestrationController.asksForUser(snapshot) || snapshot.activeTurnID != nil
            || task.snapshot.recordsUserDecision || task.snapshot.blocker != nil {
            return true
        }
        let resting = restingGoalStatuses.contains(snapshot.goalStatus ?? "") || snapshot.status == "notLoaded"
        return !resting && task.snapshot.assessedRevision != task.snapshot.revision
    }

    /// The tasks a chat turn sends compactly; their findings are not judgements (`applyChatResult`).
    static func compactTaskIDs(
        _ tasks: [OrchestrationTask], snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
        explicit: Set<OrchestrationTaskID>,
    ) -> Set<OrchestrationTaskID> {
        Set(tasks.compactMap { task in
            guard !explicit.contains(task.id), let snapshot = snapshots[task.id],
                  !hasOpenMatter(task, snapshot: snapshot) else { return nil }
            return task.id
        })
    }

    /// ID, status and the goal's first 120 characters: enough to name the task, nothing to judge it on.
    static func compactInput(_ task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot) -> TaskInput {
        TaskInput(
            taskID: task.id.rawValue, accountID: snapshot.identity.accountID.rawValue.uuidString,
            goal: String(task.source.goal.prefix(120)), nativeGoalCreatedAt: task.source.nativeGoalCreatedAt,
            goalSource: task.source.kind.rawValue, goalStatus: snapshot.goalStatus, completionCriteria: [],
            runtimeStatus: snapshot.status, messages: [], subagents: nil, workPackages: [], packageAcceptance: nil,
            modelStrategy: task.modelStrategy.kind.rawValue, availableModels: nil, acceptedActions: [],
            context: nil, jevDelegationSuggestion: nil,
        )
    }

    static func taskContext(
        _ task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot, lookup: PromptLookup,
    ) -> TaskContext? {
        guard !lookup.directChat || lookup.directChatTaskIDs.contains(task.id) else { return nil }
        return TaskContext(
            task: task, snapshot: snapshot, lookup: lookup, sessionContext: lookup.sessionContexts[snapshot.identity],
        )
    }
}
