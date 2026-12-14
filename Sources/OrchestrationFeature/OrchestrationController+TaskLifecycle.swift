import CoreDomain
import Foundation

public extension OrchestrationController {
    /// A subscriber to existing native signals; no polling, assessment or Goal mutation.
    func leadHandbackEvents() async -> AsyncStream<OrchestrationRuntimeEvent> {
        await runtime.events()
    }

    /// AppShell calls after the original report/authority is durable. Reuses a lead work package:
    /// neither the worker's Goal nor the permanent lead role is replaced or completed here.
    func registerLeadHandback(
        reportDigest: String, sourceRevision: String, originTask: OrchestrationTask,
        lead: OrchestrationSessionIdentity, contract: DelegationContract, outcome: DelegationOutcome,
        evidence: [String],
        packageBinding: (revision: Int, intakeID: OrchestrationWorkPackageID?, delegationID: String)? = nil,
    ) async -> OrchestrationWorkPackageID? {
        guard didLoad, reportDigest.count == 64, sourceRevision.count == 40,
              (reportDigest + sourceRevision).allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              let origin = originTask.responsibleSession, let goalCreatedAt = originTask.source.nativeGoalCreatedAt,
              let worker = state.tasks.first(where: { $0.id == originTask.id && !$0.isArchived }),
              worker.responsibleSession == origin, worker.source == originTask.source,
              origin.projectID == lead.projectID, origin.sessionID != lead.sessionID,
              let binding = projectLead(for: lead.projectID), binding.sessionID == lead.sessionID,
              binding.accountID == lead.accountID, binding.threadID == lead.threadID,
              let parent = state.tasks.first(where: { !$0.isArchived && $0.responsibleSession == lead })
        else { return nil }
        let reference = "worker-report-sha256:" + reportDigest
        let intakeID = packageBinding?.intakeID
        let intake = intakeID.flatMap { id in state.workPackages.first { $0.id == id } }
        let reported = state.workPackages.first { $0.sourceReferences.contains(reference) }
        guard intakeID == nil || (intake != nil && (reported == nil || reported?.id == intakeID)) else { return nil }
        let existing = intake ?? reported
        guard Self.acceptsLeadHandbackUpdate(
            existing, parent: parent, contract: contract,
            report: (reference, sourceRevision, "native-goal:\(originTask.id.rawValue)/\(goalCreatedAt)"),
            expectedRevision: packageBinding?.revision,
            intake: intake.map { ($0.id, packageBinding?.delegationID ?? "", binding.id) },
        ) else { return nil }
        if let existing, existing.sourceReferences.contains(reference),
           existing.sourceReferences.contains("git:" + sourceRevision) {
            return existing.id
        }
        let draft = Self.leadHandbackDraft(
            report: (reportDigest, sourceRevision, originTask.id, goalCreatedAt),
            lead: lead, contract: contract, outcome: outcome, evidence: evidence,
            intake: intake,
        )
        guard await saveWorkPackage(
            draft, parentTaskID: parent.id, replacing: existing?.id, expectedRevision: packageBinding?.revision,
        ) else { return nil }
        return state.workPackages.first { $0.sourceReferences.contains(reference) }?.id
    }

    private static func acceptsLeadHandbackUpdate(
        _ package: OrchestrationWorkPackage?, parent: OrchestrationTask, contract: DelegationContract,
        report: (reference: String, revision: String, goal: String), expectedRevision: Int?,
        intake: (id: OrchestrationWorkPackageID, delegation: String, lead: UUID)?,
    ) -> Bool {
        guard let package else { return intake == nil }
        guard package.parentTaskID == parent.id, package.owner == parent.responsibleSession,
              package.acceptanceCriteria == contract.acceptanceCriteria,
              package.writeBoundaries == contract.ownedFiles,
              intake.map({ package.id == $0.id && package.sourceReferences.contains("delegation:" + $0.delegation)
                      && package.sourceReferences.contains("delegation-lead:" + $0.lead.uuidString) }) ?? true
        else { return false }
        // Duplicate observations cannot reopen an already accepted revision.
        if package.sourceReferences.contains(report.reference),
           package.sourceReferences.contains("git:" + report.revision) {
            return true
        }
        let initialIntake = intake != nil && package.status == .planned
            && !package.sourceReferences.contains(where: { $0.hasPrefix("worker-report-sha256:") })
        return package.revision == expectedRevision && (initialIntake || (package.status == .waiting
                && package.sourceReferences.contains(report.reference) && package.sourceReferences
                .contains(report.goal)))
    }

    private static func leadHandbackDraft(
        report: (digest: String, revision: String, taskID: OrchestrationTaskID, goalCreatedAt: Int64),
        lead: OrchestrationSessionIdentity, contract: DelegationContract, outcome: DelegationOutcome,
        evidence: [String], intake: OrchestrationWorkPackage?,
    ) -> OrchestrationWorkPackageDraft {
        let intakeSources = (intake?.sourceReferences ?? []).filter {
            !$0.hasPrefix("worker-report-sha256:") && !$0.hasPrefix("git:")
                && !$0.hasPrefix("native-goal:") && !$0.hasPrefix("worker-outcome:")
        }
        return .init(
            title: intake?.title ?? "Lead-Abnahme: " + String(report.digest.prefix(12)),
            sourceReferences: intakeSources + [
                "worker-report-sha256:" + report.digest,
                "git:" + report.revision,
                "native-goal:\(report.taskID.rawValue)/\(report.goalCreatedAt)",
                "worker-outcome:" + outcome.rawValue,
            ],
            writeBoundaries: contract.ownedFiles, dependencies: intake?.dependencies ?? [],
            acceptanceCriteria: contract.acceptanceCriteria,
            expectedReturn: intake?.expectedReturn ?? "Geprüfte Revision/Kriterien/Belege; accepted, changesRequested "
                + "oder echte "
                + "externalDeliveryGate mit Owner und nächster Handlung an denselben Originalworker. "
                + "Gesamtauftrag, Abhängigkeiten und Lieferung prüfen; keine ACK-Schleife. "
                + "Prüfbudget: \(contract.checkBudget ?? "risikogerecht, keine rekursive Review").",
            status: .resultSubmitted,
            statusReason: "Lead \(lead.sessionID.rawValue) prüft den Originalreport und entscheidet konkret.",
            newEvidenceReferences: evidence, activeChildThreadID: nil,
        )
    }

    /// Projects the already validated lead decision; acceptance does not integrate or deliver code.
    /// Both a correction and an external gate remain visible with their concrete owner/action reason.
    func recordLeadHandbackTaskDecision(
        packageID: OrchestrationWorkPackageID, expectedRevision: Int, reportDigest: String,
        sourceRevision: String, lead: OrchestrationSessionIdentity,
        accepted: Bool, reason: String, evidence: [String],
    ) async -> Bool {
        guard let package = state.workPackages.first(where: { $0.id == packageID }),
              package.owner == lead, package.revision == expectedRevision,
              package.sourceReferences.contains("worker-report-sha256:" + reportDigest),
              package.sourceReferences.contains("git:" + sourceRevision),
              let binding = projectLead(for: lead.projectID), binding.sessionID == lead.sessionID,
              binding.accountID == lead.accountID, binding.threadID == lead.threadID,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !evidence.isEmpty
        else { return false }
        return await saveWorkPackage(.init(
            title: package.title, sourceReferences: package.sourceReferences,
            writeBoundaries: package.writeBoundaries, dependencies: package.dependencies,
            acceptanceCriteria: package.acceptanceCriteria, expectedReturn: package.expectedReturn,
            status: accepted ? .verified : .waiting, statusReason: reason,
            newEvidenceReferences: evidence, activeChildThreadID: nil,
        ), parentTaskID: package.parentTaskID, replacing: package.id, expectedRevision: expectedRevision)
    }

    /// A start declined before any worker existed ends its unreported plan intake: dependents are
    /// then refused instead of waiting forever, and the parent no longer counts the package as open.
    @discardableResult
    func cancelDelegationIntake(delegationID: String, reason: String) async -> Bool {
        guard let package = state.workPackages.first(where: {
            $0.status == .planned && $0.sourceReferences.contains("delegation:" + delegationID)
                && $0.sourceReferences.contains(where: { $0.hasPrefix("delegation-plan:") })
                && !$0.sourceReferences.contains(where: { $0.hasPrefix("worker-report-sha256:") })
        }) else { return false }
        return await saveWorkPackage(.init(
            title: package.title, sourceReferences: package.sourceReferences,
            writeBoundaries: package.writeBoundaries, dependencies: package.dependencies,
            acceptanceCriteria: package.acceptanceCriteria, expectedReturn: package.expectedReturn,
            status: .cancelled, statusReason: reason, newEvidenceReferences: [], activeChildThreadID: nil,
        ), parentTaskID: package.parentTaskID, replacing: package.id, expectedRevision: package.revision)
    }

    @discardableResult
    func startNewTask(
        replacing id: OrchestrationTaskID, instruction: String, criteria: [String],
        quality: WorkflowQualitySelection? = nil,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0.id == id && !$0.isArchived }),
              state.tasks[index].source.kind == .explicitInstruction,
              let identity = state.tasks[index].responsibleSession
        else { return false }
        let goal = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = criteria.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !goal.isEmpty, goal.count <= 8000, normalized.count <= 12,
              normalized.allSatisfy({ $0.count <= 1000 })
        else {
            notice = String(localized: "Auftrag erforderlich; höchstens 12 Abnahmekriterien.", bundle: .main)
            return false
        }
        generation += 1
        let replacement = replaceTask(
            at: index, source: .init(kind: .explicitInstruction, reference: "user", goal: goal),
            criteria: normalized,
        )
        if let quality, let replacementIndex = state.tasks.firstIndex(where: { $0.id == replacement.id }) {
            var metadata = state.tasks[replacementIndex].workflow ?? .init()
            metadata.risk = quality.risk
            metadata.securityRelevant = quality.securityRelevant
            metadata.visibleChange = quality.visibleChange
            state.tasks[replacementIndex].workflow = metadata
        }
        if state.settings.selectedSessions.contains(identity) {
            enqueue(replacement.id)
        }
        do { try await persist() } catch { fail(error); return false }
        scheduleEvaluation()
        return true
    }
}

extension OrchestrationController {
    func taskIndex(for snapshot: OrchestrationRuntimeSnapshot, replacing index: Int) -> Int {
        let source = state.tasks[index].source
        guard source.kind == .nativeGoal else { return index }
        guard let goal = snapshot.goal else {
            _ = replaceTask(
                at: index, source: .init(kind: .explicitInstruction, reference: "user", goal: ""), criteria: [],
            )
            return state.tasks.endIndex - 1
        }
        guard let createdAt = snapshot.nativeGoalCreatedAt else { return index }
        let newGoal = source.nativeGoalCreatedAt.map { $0 != createdAt } ?? (source.goal != goal)
        guard newGoal else { return index }
        // Legacy records have no goal creation timestamp. Preserve a differing old
        // objective rather than silently overwriting it on the first identity-aware read.
        _ = replaceTask(
            at: index,
            source: .init(
                kind: .nativeGoal, reference: source.reference, revision: snapshot.revision,
                goal: goal, nativeGoalCreatedAt: createdAt,
            ),
            criteria: [],
        )
        return state.tasks.endIndex - 1
    }

    private func replaceTask(
        at index: Int, source: OrchestrationTaskSource, criteria: [String],
    ) -> OrchestrationTask {
        let previous = state.tasks[index]
        let next = OrchestrationTask(
            source: source, projectReferences: previous.projectReferences,
            responsibleSession: previous.responsibleSession,
            involvedSessions: previous.responsibleSession.map { [$0] } ?? [],
            snapshot: .init(
                revision: 0, completionCriteria: criteria,
                model: previous.snapshot.model, reasoningEffort: previous.snapshot.reasoningEffort,
                configuredProvider: previous.snapshot.configuredProvider, capturedAt: Date(),
            ),
            modelStrategy: previous.modelStrategy,
        )
        state.tasks[index].archivedAt = Date()
        state.tasks[index].snapshot.isFresh = false
        if let owner = previous.responsibleSession {
            invalidateWorkPackageExecutions(owner: owner)
        }
        archiveDecisions(for: previous.id)
        snapshots[previous.id] = nil
        pending.removeAll { $0 == previous.id }
        dependencyRefreshes.remove(previous.id)
        state.tasks.append(next)
        enqueueDependents(of: previous.id)
        return next
    }

    func archiveDecisions(for id: OrchestrationTaskID) {
        for index in state.journal.indices where state.journal[index].taskID == id {
            switch state.journal[index].deliveryState {
            case .proposed, .preparingDelivery:
                state.journal[index].deliveryState = .cancelled
            case .accepted:
                state.journal[index].deliveryState = .superseded
            default: continue
            }
            let explanation = String(
                localized: "Der Auftrag ist archiviert. Eine bereits erfolgte Ausführung bleibt erhalten.",
                bundle: .main,
            )
            state.journal[index].outcome = [state.journal[index].outcome, explanation]
                .compactMap(\.self).joined(separator: "\n")
            state.journal[index].updatedAt = Date()
        }
    }
}
