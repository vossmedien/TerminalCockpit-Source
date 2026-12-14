import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

/// Existing durable coordination records and fresh original observations; no mobile task store.
enum CockpitCompanionProjectDetails {
    static func receipt(
        _ native: NativeInstructionReceipt, commandID: UUID, target: CompanionSessionBinding,
    ) -> CompanionCommandReceipt {
        var result = CompanionCommandReceipt(
            commandID: commandID, binding: target, intentID: native.intentID,
            phase: native.phase.rawValue, updatedAt: native.updatedAt,
        )
        result.nativeReceiptID = native.receiptID.uuidString
        result.nativeTurnID = native.nativeTurnID
        result.actionSlotID = target.leadBindingID?.uuidString
        result.waitReason = native.detail
        result.source = "NativeInstructionJournal"
        result.nativeDeliveryObservedAt = [.accepted, .resultSubmitted, .verified].contains(native.phase)
            ? native.updatedAt : nil
        result.effectObservedAt = native.phase == .verified ? native.updatedAt : nil
        result.resultObservedAt = [.resultSubmitted, .verified].contains(native.phase) ? native.updatedAt : nil
        return result
    }

    @MainActor
    static func populate(
        _ project: inout CompanionProjectCoordinationSnapshot, native: OrchestrationRuntimeSnapshot?,
        state: OrchestrationState, bindings: [UUID: CompanionSessionBinding], now: Date,
        index: CockpitCompanionProjectIndex? = nil,
    ) {
        let index = index ?? CockpitCompanionProjectIndex(state: state)
        populateNative(&project, native: native, state: state, now: now)
        project.contacts = contacts(
            project,
            decisions: index.decisions[project.projectID] ?? [],
            bindings: bindings,
            now: now,
        )
        project.workPackages = packages(project, index: index, bindings: bindings, now: now)
    }

    private static func populateNative(
        _ project: inout CompanionProjectCoordinationSnapshot, native: OrchestrationRuntimeSnapshot?,
        state: OrchestrationState, now: Date,
    ) {
        if let native, let lead = project.coordinator, matches(native.identity, binding: lead, now: now),
           native.capturedAt <= now, native.capturedAt >= now.addingTimeInterval(-90) {
            project.model = native.configuredModel?.model
            project.reasoning = native.configuredModel?.reasoningEffort
            let task = state.tasks.first {
                !$0.isArchived && $0.responsibleSession == native.identity && $0.snapshot.isFresh
                    && $0.snapshot.capturedAt <= now && $0.snapshot.capturedAt >= now.addingTimeInterval(-90)
                    && ($0.source.kind != .nativeGoal || (native.nativeGoalCreatedAt != nil
                            && $0.source.nativeGoalCreatedAt == native.nativeGoalCreatedAt))
            }
            project.activeWork = task?.snapshot.currentStep ?? (native.activeTurnID == nil ? nil : native.goal)
            project.waitReason = task?.snapshot.blocker?.summary
        }
    }

    private static func contacts(
        _ project: CompanionProjectCoordinationSnapshot, decisions: [OrchestrationDecision],
        bindings: [UUID: CompanionSessionBinding], now: Date,
    ) -> [CompanionCoordinationContact]? {
        let contacts = decisions.compactMap { decision -> CompanionCoordinationContact? in
            guard let target = bindings[decision.target.sessionID.rawValue],
                  target.projectPath == project.projectPath,
                  matches(decision.target, binding: target, now: now) else { return nil }
            var contact = CompanionCoordinationContact(
                id: decision.actionID.uuidString, requestID: decision.actionID, sourceSessionID: nil,
                target: target, cause: decision.reason, createdAt: decision.createdAt,
            )
            contact.route = decision.actionKind?.rawValue
            contact.answer = decision.responseComplete == true ? decision.response : nil
            return contact
        }
        return decisions.isEmpty || !contacts.isEmpty ? contacts : nil
    }

    @MainActor
    private static func packages(
        _ project: CompanionProjectCoordinationSnapshot, index: CockpitCompanionProjectIndex,
        bindings: [UUID: CompanionSessionBinding], now: Date,
    ) -> [CompanionWorkPackageSnapshot] {
        (index.packages[project.projectID] ?? []).filter { package in
            index.ownedTasks.contains(.init(task: package.parentTaskID, owner: package.owner))
        }.map { package in
            var result = CompanionWorkPackageSnapshot(
                id: package.id.rawValue.uuidString, revision: String(package.revision),
                title: package.title, phase: package.status.rawValue,
            )
            result.parent = bindings[package.owner.sessionID.rawValue].flatMap {
                matches(package.owner, binding: $0, now: now) && $0.projectPath == project.projectPath ? $0 : nil
            }
            let workers = package.executions.compactMap { execution in
                let candidates = bindings.values.filter {
                    $0.projectID == project.projectID && $0.projectPath == project.projectPath
                        && $0.accountID == execution.accountID.rawValue && $0.threadID == execution.threadID
                        && execution.parentThreadID == package.owner.threadID && $0.isCurrent(now: now)
                }
                return candidates.count == 1 ? candidates.first : nil
            }
            result.workers = workers.count == package.executions.count ? workers : nil
            result.ownedPaths = package.writeBoundaries
            result.evidenceReference = package.evidence.isEmpty ? nil
                : package.evidence.map(\.reference).joined(separator: "\n")
            return result
        }
    }

    /// A peer receipt identifies native transport input, never an outgoing phone command.
    @MainActor
    static func peerContact(
        _ record: NativeInstructionRecord, projectID: UUID, projectPath: String,
        binding: CompanionSessionBinding, now: Date,
    ) -> CompanionCoordinationContact? {
        let receipt = record.receipt
        let accepted = [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
        guard receipt.authorizationScope == "session-note", let note = receipt.authorizationID, !note.isEmpty,
              receipt.intentID == "session-note:" + note, receipt.launchPlan == nil,
              binding.isCurrent(now: now), binding.projectID == projectID, binding.projectPath == projectPath,
              receipt.target.engineIdentifier == "codex", receipt.target.projectID.rawValue == projectID,
              receipt.target.sessionID.rawValue == binding.sessionID,
              receipt.target.accountID.rawValue == binding.accountID, receipt.target.threadID == binding.threadID,
              receipt.dispatchRuntimeRevision == binding.frontendGeneration,
              receipt.observedRuntimeRevision.map({ $0 == binding.frontendGeneration }) ?? true,
              !accepted || (receipt.observedThreadID == binding.threadID && receipt.nativeTurnID?.isEmpty == false)
        else { return nil }
        var contact = CompanionCoordinationContact(
            id: receipt.intentID, requestID: receipt.receiptID, sourceSessionID: nil, target: binding,
            cause: CockpitRootView.companionChatMessageStatus(receipt), createdAt: receipt.queuedAt,
        )
        contact.sender = record.senderIdentifier
        contact.route = receipt.authorizationScope
        // The journal does not retain an original phone F/B receipt or the peer's final answer.
        return contact
    }

    /// Worker-link milestones are not a fresh Goal observation or a delivered revision.
    static func workerPackages(
        projectID: UUID, links: [SessionID: WorkerLink],
    ) -> [CompanionWorkPackageSnapshot] {
        links.values.filter { $0.projectID?.rawValue == projectID }
            .sorted { $0.delegationID < $1.delegationID }.map { link in
                let goal = link.handoff?.goal?.trimmingCharacters(in: .whitespacesAndNewlines)
                var package = CompanionWorkPackageSnapshot(
                    id: "cockpit-delegation:" + link.delegationID, revision: "unversioniert",
                    title: goal.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) } ?? "Delegation " + link
                        .delegationID,
                    phase: link.accepted == true ? "adopted" : link.reported ? "reported" : "started",
                )
                package.worktree = link.worktree
                package.branch = link.branch
                package.ownedPaths = link.contract?.ownedFiles
                return package
            }
    }

    private static func matches(
        _ identity: OrchestrationSessionIdentity, binding: CompanionSessionBinding, now: Date,
    ) -> Bool {
        binding.isCurrent(now: now) && identity.projectID.rawValue == binding.projectID
            && identity.sessionID.rawValue == binding.sessionID && identity.accountID.rawValue == binding.accountID
            && identity.threadID == binding.threadID && identity.runtimeIdentifier == binding.backendGeneration
    }
}
