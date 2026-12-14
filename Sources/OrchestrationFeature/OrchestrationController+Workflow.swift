import CoreDomain
import Foundation

public extension OrchestrationController {
    /// An explicit human assessment, bound to the currently displayed semantic contract.
    @discardableResult
    func recordWorkflowAssessment(
        _ assessment: WorkflowCriterionAssessment, taskID: OrchestrationTaskID, expectedContractRevision: String,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0.id == taskID && !$0.isArchived }) else { return false }
        guard let row = WorkflowTaskProjection.make(state: state).first(where: { $0.id == taskID })
        else { return false }
        guard row.contractRevision == expectedContractRevision,
              assessment.contractRevision == expectedContractRevision,
              row.criteria.contains(where: { $0.id == assessment.criterionID }) else {
            notice = "Vertrag geändert. Kriterien neu laden; diese Bewertung wurde nicht gespeichert."
            return false
        }
        let previous = state.tasks[index]
        var metadata = previous.workflow ?? .init()
        metadata.assessments.removeAll {
            $0.criterionID == assessment.criterionID && $0.contractRevision == expectedContractRevision
        }
        metadata.assessments.append(assessment)
        do { try metadata.validate() } catch { fail(error); return false }
        state.tasks[index].workflow = metadata
        let submitted = state.tasks[index]
        do { try await persist(); notice = nil; return true } catch {
            restoreWorkflowTasks(previous: [previous], submitted: [submitted])
            fail(error)
            return false
        }
    }

    /// Imports definitions only. It never selects sessions, schedules evaluations or sends instructions.
    @discardableResult
    func importWorkflowDocument(
        _ read: WorkflowDocumentRead, sessionLinks: [SessionID: OrchestrationSessionIdentity] = [:],
        allowedProjectPaths: Set<String>, expectedPath: String? = nil,
    ) async -> Bool {
        guard expectedPath == nil || expectedPath == read.canonicalPath else {
            notice = "Die Quelle verweist jetzt auf eine andere Datei. Letzter gültiger Stand bleibt erhalten."
            return false
        }
        do { try WorkflowDocumentParser.validate(read.document) } catch { fail(error); return false }
        let definitions = read.document.tasks
        guard definitions.allSatisfy({ $0.projectPath.map(allowedProjectPaths.contains) ?? true }) else {
            notice = "Dokument nennt ein fremdes Projekt. Quelle prüfen; letzter gültiger Stand bleibt erhalten."
            return false
        }
        let previous = state.tasks.filter { $0.workflow?.document?.path == read.canonicalPath }
        let goals = Dictionary(state.tasks.filter { !$0.isArchived && $0.source.kind == .nativeGoal }
            .compactMap { task in task.responsibleSession.flatMap { owner in
                task.source.nativeGoalCreatedAt.map { (owner.sessionID, $0) }
            } }) { first, _ in first }
        let replacement = WorkflowDocumentImport.tasks(
            read: read, previous: previous, sessionLinks: sessionLinks, goalLinks: goals,
            goalRevisions: WorkflowTaskBinding.goalRevisions(in: state.tasks),
        )
        if previous == replacement {
            notice = nil; return true
        }
        let oldIDs = Set(previous.map(\.id))
        state.tasks.removeAll { oldIDs.contains($0.id) }
        state.tasks.append(contentsOf: replacement)
        do {
            _ = try state.bounded()
            try await persist()
            notice = nil
            return true
        } catch {
            restoreWorkflowTasks(previous: previous, submitted: replacement)
            fail(error)
            return false
        }
    }
}

public extension OrchestrationController {
    /// A named acceptance for the displayed contract. It never bypasses criteria or required stages.
    @discardableResult
    func recordWorkflowAcceptance(
        taskID: OrchestrationTaskID, expectedContractRevision: String,
        acceptedBy: String, candidate: String, note: String,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0.id == taskID && !$0.isArchived }),
              let row = WorkflowTaskProjection.make(state: state).first(where: { $0.id == taskID }),
              row.contractRevision == expectedContractRevision,
              row.acceptanceBlockers.allSatisfy(\.isManualAcceptance)
        else {
            notice = "Abnahme nicht gespeichert: Vertrag geändert oder Pflichtnachweis fehlt."
            return false
        }
        let previous = state.tasks[index]
        var metadata = previous.workflow ?? .init()
        metadata.acceptance = .init(
            acceptedBy: acceptedBy, candidate: candidate, note: note,
            contractRevision: expectedContractRevision,
        )
        do { try metadata.validate() } catch { fail(error); return false }
        state.tasks[index].workflow = metadata
        let submitted = state.tasks[index]
        do {
            try await persist()
            notice = nil
            return true
        } catch {
            restoreWorkflowTasks(previous: [previous], submitted: [submitted])
            fail(error)
            return false
        }
    }

    /// Records one stage evidence for the displayed contract; the revision is written by the app.
    @discardableResult
    func recordWorkflowEvidence(
        _ evidence: WorkflowStageEvidence, taskID: OrchestrationTaskID, expectedContractRevision: String,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0.id == taskID && !$0.isArchived }),
              let row = WorkflowTaskProjection.make(state: state).first(where: { $0.id == taskID }),
              row.contractRevision == expectedContractRevision
        else {
            notice = "Nachweis nicht gespeichert: Vertrag geändert; bitte Aufgabe neu laden."
            return false
        }
        var current = evidence
        current.revision = expectedContractRevision
        let previous = state.tasks[index]
        var metadata = previous.workflow ?? .init()
        metadata.evidence.removeAll { $0.stage == current.stage && $0.revision == expectedContractRevision }
        metadata.evidence.append(current)
        do { try metadata.validate() } catch { fail(error); return false }
        state.tasks[index].workflow = metadata
        let submitted = state.tasks[index]
        do {
            try await persist()
            notice = nil
            return true
        } catch {
            restoreWorkflowTasks(previous: [previous], submitted: [submitted])
            fail(error)
            return false
        }
    }

    /// Classifies the displayed contract. Changing it invalidates older assessments through the revision.
    @discardableResult
    func updateWorkflowQuality(
        taskID: OrchestrationTaskID, expectedContractRevision: String, selection: WorkflowQualitySelection,
    ) async -> Bool {
        guard let index = state.tasks.firstIndex(where: { $0.id == taskID && !$0.isArchived }),
              let row = WorkflowTaskProjection.make(state: state).first(where: { $0.id == taskID }),
              row.contractRevision == expectedContractRevision
        else {
            notice = "Risikoklasse nicht gespeichert: Vertrag geändert; bitte Aufgabe neu laden."
            return false
        }
        let previous = state.tasks[index]
        var metadata = previous.workflow ?? .init()
        metadata.risk = selection.risk
        metadata.securityRelevant = selection.securityRelevant
        metadata.visibleChange = selection.visibleChange
        do { try metadata.validate() } catch { fail(error); return false }
        state.tasks[index].workflow = metadata
        let submitted = state.tasks[index]
        do {
            try await persist()
            notice = nil
            return true
        } catch {
            restoreWorkflowTasks(previous: [previous], submitted: [submitted])
            fail(error)
            return false
        }
    }
}

extension OrchestrationController {
    private func restoreWorkflowTasks(previous: [OrchestrationTask], submitted: [OrchestrationTask]) {
        let submittedByID = Dictionary(uniqueKeysWithValues: submitted.map { ($0.id, $0) })
        let oldByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        var restored = Set<OrchestrationTaskID>()
        state.tasks = state.tasks.compactMap { current in
            guard current == submittedByID[current.id] else { return current }
            restored.insert(current.id)
            return oldByID[current.id]
        }
        let present = Set(state.tasks.map(\.id))
        state.tasks.append(contentsOf: previous.filter { !present.contains($0.id) && !restored.contains($0.id) })
    }
}
