import CoreDomain
import Foundation

public extension OrchestrationController {
    @discardableResult
    func saveWorkPackage(
        _ draft: OrchestrationWorkPackageDraft, parentTaskID: OrchestrationTaskID,
        replacing packageID: OrchestrationWorkPackageID? = nil, expectedRevision: Int? = nil,
    ) async -> Bool {
        guard let parent = state.tasks.first(where: { $0.id == parentTaskID && !$0.isArchived }),
              let owner = parent.responsibleSession,
              let parentThreadID = owner.threadID,
              state.settings.selectedSessions.contains(owner),
              let normalized = normalizedWorkPackageDraft(draft)
        else { return invalidWorkPackage() }

        let existingIndex = packageID.flatMap { id in state.workPackages.firstIndex { $0.id == id } }
        guard packageID == nil || existingIndex != nil,
              existingIndex.map({ state.workPackages[$0].parentTaskID == parentTaskID
                      && state.workPackages[$0].owner == owner
                      && state.workPackages[$0].revision == expectedRevision }) ?? true
        else { return invalidWorkPackage() }

        let original = state
        let now = Date()
        var package = existingIndex.map { state.workPackages[$0] } ?? OrchestrationWorkPackage(
            parentTaskID: parentTaskID, owner: owner, title: normalized.title,
            expectedReturn: normalized.expectedReturn, createdAt: now, updatedAt: now,
        )
        guard updatePackage(
            &package, from: normalized, parent: parent, parentThreadID: parentThreadID, now: now,
        ) else { return invalidWorkPackage() }
        if let existingIndex {
            state.workPackages[existingIndex] = package
        } else {
            state.workPackages.append(package)
        }
        do {
            _ = try state.bounded()
        } catch let OrchestrationStateValidationError.workPackageLimitExceeded(_, limit) {
            state = original
            notice = String(
                localized: "Planobergrenze erreicht (\(limit) offene oder noch benötigte Arbeitspakete).",
                bundle: .main,
            )
            return false
        } catch {
            state = original
            return invalidWorkPackage()
        }
        return await commitWorkPackage(original: original, parentTaskID: parentTaskID)
    }

    /// TC#135: the delegations whose plan intake is still `planned` without a structured report, the ones a
    /// text decision used to leave behind; nil until the stored state is loaded.
    var plannedDelegationIntakes: [String]? {
        guard didLoad else { return nil }
        return state.workPackages.compactMap { package in
            guard package.status == .planned,
                  package.sourceReferences.contains(where: { $0.hasPrefix("delegation-plan:") }),
                  !package.sourceReferences.contains(where: { $0.hasPrefix("worker-report-sha256:") })
            else { return nil }
            let prefix = "delegation:"
            return package.sourceReferences.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
    }

    /// TC#135: a plan intake follows its text-decided delegation, as `cancelDelegationIntake` does for a decline:
    /// `verified` releases its `depends_on` successors, `cancelled` refuses them, and both let the archive take it.
    /// Only the bound lead's own intake moves: still `planned`, no structured report, the sources of this
    /// delegation and of the current binding, owned by the lead's exactly bound live task. Anything else stays.
    @discardableResult
    func settleDelegationIntake(
        delegationID: String, leadBinding: ProjectLeadBinding, status: OrchestrationWorkPackageStatus,
        reason: String, evidence: [String],
    ) async -> Bool {
        guard [.verified, .cancelled].contains(status), projectLead(for: leadBinding.projectID) == leadBinding,
              let package = state.workPackages.first(where: {
                  $0.status == .planned && $0.sourceReferences.contains("delegation:" + delegationID)
                      && $0.sourceReferences.contains("delegation-lead:" + leadBinding.id.uuidString)
                      && $0.sourceReferences.contains(where: { $0.hasPrefix("delegation-plan:") })
                      && !$0.sourceReferences.contains(where: { $0.hasPrefix("worker-report-sha256:") })
              }),
              let parent = state.tasks.first(where: { $0.id == package.parentTaskID && !$0.isArchived }),
              let lead = parent.responsibleSession, lead == package.owner, lead.projectID == leadBinding.projectID,
              lead.sessionID == leadBinding.sessionID, lead.accountID == leadBinding.accountID,
              lead.threadID == leadBinding.threadID
        else { return false }
        return await saveWorkPackage(.init(
            title: package.title, sourceReferences: package.sourceReferences,
            writeBoundaries: package.writeBoundaries, dependencies: package.dependencies,
            acceptanceCriteria: package.acceptanceCriteria, expectedReturn: package.expectedReturn,
            status: status, statusReason: reason, newEvidenceReferences: evidence, activeChildThreadID: nil,
        ), parentTaskID: package.parentTaskID, replacing: package.id, expectedRevision: package.revision)
    }
}

private extension OrchestrationController {
    func commitWorkPackage(original: OrchestrationState, parentTaskID: OrchestrationTaskID) async -> Bool {
        generation += 1
        dependencyRefreshes.insert(parentTaskID)
        enqueue(parentTaskID)
        do {
            try await persist()
            scheduleEvaluation()
            return true
        } catch {
            restoreAfterFailedSave(original)
            fail(error)
            return false
        }
    }
}

extension OrchestrationController {
    func refreshWorkPackageExecutions(parentTaskID: OrchestrationTaskID, snapshot: OrchestrationRuntimeSnapshot) {
        for index in state.workPackages.indices where state.workPackages[index].parentTaskID == parentTaskID {
            for executionIndex in state.workPackages[index].executions.indices {
                let threadID = state.workPackages[index].executions[executionIndex].threadID
                guard let child = snapshot.subagents?.items.first(where: { $0.threadID == threadID }) else {
                    state.workPackages[index].executions[executionIndex].isFresh = false
                    continue
                }
                state.workPackages[index].executions[executionIndex].nativeStatus = child.status
                state.workPackages[index].executions[executionIndex].model = child.model
                state.workPackages[index].executions[executionIndex].reasoningEffort = child.reasoningEffort
                state.workPackages[index].executions[executionIndex].observedAt = snapshot.capturedAt
                state.workPackages[index].executions[executionIndex].isFresh = true
            }
        }
    }

    func invalidateWorkPackageExecutions(owner: OrchestrationSessionIdentity? = nil) {
        for packageIndex in state.workPackages.indices
            where owner == nil || state.workPackages[packageIndex].owner == owner {
            for executionIndex in state.workPackages[packageIndex].executions.indices {
                state.workPackages[packageIndex].executions[executionIndex].isFresh = false
            }
        }
    }
}

private extension OrchestrationController {
    func invalidWorkPackage() -> Bool {
        notice = String(localized: "Arbeitspaket oder native Zuordnung ist nicht mehr gültig.", bundle: .main)
        return false
    }

    func normalizedWorkPackageDraft(_ draft: OrchestrationWorkPackageDraft) -> OrchestrationWorkPackageDraft? {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedReturn = draft.expectedReturn.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = draft.statusReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sources = normalizedLines(draft.sourceReferences)
        let boundaries = normalizedLines(draft.writeBoundaries)
        let criteria = normalizedLines(draft.acceptanceCriteria)
        let evidence = normalizedLines(draft.newEvidenceReferences)
        guard !title.isEmpty, title.count <= 240, !expectedReturn.isEmpty, expectedReturn.count <= 2000,
              !sources.isEmpty, !boundaries.isEmpty, !criteria.isEmpty,
              sources.count <= 12, boundaries.count <= 24, criteria.count <= 12, evidence.count <= 8,
              draft.dependencies.count <= 12,
              (sources + boundaries + criteria + evidence).allSatisfy({ $0.count <= 1000 }),
              reason.map({ $0.count <= 2000 }) ?? true,
              ![.waiting, .blocked, .failed].contains(draft.status) || reason?.isEmpty == false
        else { return nil }
        return .init(
            title: title, sourceReferences: sources, writeBoundaries: boundaries,
            dependencies: draft.dependencies,
            acceptanceCriteria: criteria, expectedReturn: expectedReturn,
            status: draft.status, statusReason: reason?.isEmpty == true ? nil : reason,
            newEvidenceReferences: evidence, activeChildThreadID: draft.activeChildThreadID,
        )
    }

    func normalizedLines(_ lines: [String]) -> [String] {
        lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func updatePackage(
        _ package: inout OrchestrationWorkPackage, from draft: OrchestrationWorkPackageDraft,
        parent: OrchestrationTask, parentThreadID: String, now: Date,
    ) -> Bool {
        let previous = package
        applyPackageContract(&package, draft: draft)
        package.status = draft.status
        package.statusReason = draft.statusReason
        guard reconcilePackageVerification(&package, previous: previous, draft: draft) else { return false }
        for reference in draft.newEvidenceReferences
            where !package.evidence.contains(where: { $0.reference == reference }) {
            package.evidence.append(.init(reference: reference, recordedAt: now))
        }
        guard package.evidence.count <= 24,
              ![.resultSubmitted, .integrated, .verified].contains(package.status) || !package.evidence.isEmpty,
              linkExecution(
                  &package,
                  childThreadID: draft.activeChildThreadID,
                  parent: parent,
                  parentThreadID: parentThreadID,
                  now: now,
              )
        else { return false }
        guard package.revision < Int.max else { return false }
        package.revision += 1
        package.updatedAt = now
        if let result = package.resultPackage {
            guard let refreshed = try? WorkResultPackageReferences.refresh(result, package: package)
            else { return false }
            package.resultPackage = refreshed
        }
        return true
    }

    func applyPackageContract(_ package: inout OrchestrationWorkPackage, draft: OrchestrationWorkPackageDraft) {
        package.title = draft.title
        package.sourceReferences = draft.sourceReferences
        package.writeBoundaries = draft.writeBoundaries
        package.dependencies = draft.dependencies
        package.acceptanceCriteria = draft.acceptanceCriteria
        package.expectedReturn = draft.expectedReturn
    }

    func reconcilePackageVerification(
        _ package: inout OrchestrationWorkPackage, previous: OrchestrationWorkPackage,
        draft: OrchestrationWorkPackageDraft,
    ) -> Bool {
        guard let before = try? WorkResultPackageProjection.semanticContractDigest(previous),
              let after = try? WorkResultPackageProjection.semanticContractDigest(package) else { return false }
        guard [.integrated, .verified].contains(draft.status) else { return true }
        if before != after,
           previous.resultPackage != nil || !previous.evidence.isEmpty
           || [.integrated, .verified].contains(previous.status) {
            package.status = .resultSubmitted
            package.statusReason = "Paketvertrag verändert; bisherige Belege benötigen eine neue fachliche Prüfung."
            return true
        }
        // An unchanged, explicitly verified package keeps its prior acceptance, including legacy data.
        if [.integrated, .verified].contains(previous.status) {
            return true
        }
        guard let result = previous.resultPackage,
              !WorkResultPackageReferences.matchesCurrentContract(result, package: package) else { return true }
        // Historical output alone cannot certify a different or unbound contract. New evidence is
        // admitted only with this explicit verification transition, never as an automatic pass.
        return draft.newEvidenceReferences.contains { reference in
            !previous.evidence.contains(where: { $0.reference == reference })
        }
    }

    func linkExecution(
        _ package: inout OrchestrationWorkPackage, childThreadID: String?,
        parent: OrchestrationTask, parentThreadID: String, now: Date,
    ) -> Bool {
        guard let childThreadID else {
            package.activeExecutionThreadID = nil
            return true
        }
        if package.activeExecutionThreadID == childThreadID {
            return true
        }
        guard parent.snapshot.isFresh,
              let child = parent.snapshot.subagents?.items.first(where: { $0.threadID == childThreadID }),
              !state.workPackages.contains(where: {
                  $0.id != package.id && $0.owner.accountID == package.owner.accountID
                      && $0.activeExecutionThreadID == childThreadID
              })
        else { return false }
        if !package.executions.contains(where: { $0.threadID == childThreadID }) {
            guard package.executions.count < 16 else { return false }
            package.executions.append(.init(
                accountID: package.owner.accountID, parentThreadID: parentThreadID,
                threadID: childThreadID, linkedAt: now,
                nativeStatus: child.status, model: child.model,
                reasoningEffort: child.reasoningEffort, observedAt: now, isFresh: true,
            ))
        }
        package.activeExecutionThreadID = childThreadID
        return true
    }
}
