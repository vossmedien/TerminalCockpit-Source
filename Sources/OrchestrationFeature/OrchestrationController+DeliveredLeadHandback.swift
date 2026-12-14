import CoreDomain
import Foundation

public extension OrchestrationController {
    /// A delivered lead handback may complete only the exact original native-goal task it names.
    /// The lead's long-lived assignment remains open and is never used as the completion target.
    func completeDeliveredLeadHandbackOrigin(
        reportDigest: String, sourceRevision: String, origin: OrchestrationSessionIdentity,
        lead: OrchestrationSessionIdentity, goalCreatedAt: Int64, objective: String,
    ) async -> OrchestrationTask? {
        guard deliveredLeadHandbackWorkAllowed(),
              let index = deliveredLeadHandbackOriginIndex(
                  reportDigest: reportDigest, sourceRevision: sourceRevision, origin: origin, lead: lead,
                  goalCreatedAt: goalCreatedAt, objective: objective,
              )
        else { return nil }
        let task = state.tasks[index]
        if task.snapshot.status == .completed, task.snapshot.isFresh {
            return task
        }

        let original = state
        let now = Date()
        state.tasks[index].snapshot.status = .completed
        state.tasks[index].snapshot.currentStep = nil
        state.tasks[index].snapshot.isFresh = true
        state.tasks[index].snapshot.capturedAt = now
        state.tasks[index].snapshot.assessedAt = now
        let evidence = OrchestrationEvidenceReference(
            reference: "lead-handback:" + reportDigest + ":" + sourceRevision,
            summary: "Gelieferte Lead-Abnahme für das exakt gebundene native Ziel.", recordedAt: now,
        )
        state.tasks[index].snapshot.evidence = Array((state.tasks[index].snapshot.evidence + [evidence]).suffix(8))
        enqueueDependents(of: task.id)
        guard (try? state.bounded()) != nil else {
            state = original
            return nil
        }
        generation += 1
        return await persistDeliveredLeadHandbackOrigin(
            original: original, expected: task, reportDigest: reportDigest, sourceRevision: sourceRevision,
            origin: origin, lead: lead, goalCreatedAt: goalCreatedAt, objective: objective,
        )
    }

    private func persistDeliveredLeadHandbackOrigin(
        original: OrchestrationState, expected: OrchestrationTask, reportDigest: String,
        sourceRevision: String, origin: OrchestrationSessionIdentity, lead: OrchestrationSessionIdentity,
        goalCreatedAt: Int64, objective: String,
    ) async -> OrchestrationTask? {
        do {
            try await persist()
            guard deliveredLeadHandbackWorkAllowed(),
                  let index = deliveredLeadHandbackOriginIndex(
                      reportDigest: reportDigest, sourceRevision: sourceRevision, origin: origin, lead: lead,
                      goalCreatedAt: goalCreatedAt, objective: objective,
                  )
            else { return nil }
            let current = state.tasks[index]
            guard current.id == expected.id, current.source == expected.source,
                  current.snapshot.status == .completed, current.snapshot.isFresh,
                  deliveredLeadHandbackSession(current.responsibleSession, matches: origin)
            else { return nil }
            scheduleEvaluation()
            return current
        } catch {
            restoreAfterFailedSave(original)
            fail(error)
            return nil
        }
    }

    private func deliveredLeadHandbackWorkAllowed() -> Bool {
        workAllowed() && !isPaused && state.settings.enabled && state.settings.mode == .steer
    }

    private func deliveredLeadHandbackOriginIndex(
        reportDigest: String, sourceRevision: String, origin: OrchestrationSessionIdentity,
        lead: OrchestrationSessionIdentity, goalCreatedAt: Int64, objective: String,
    ) -> Int? {
        let report = "worker-report-sha256:" + reportDigest
        let packages = state.workPackages.filter {
            $0.status == .verified && deliveredLeadHandbackSession($0.owner, matches: lead)
                && $0.sourceReferences.contains(report)
                && $0.sourceReferences.contains("git:" + sourceRevision)
        }
        guard didLoad, reportDigest.count == 64, sourceRevision.count == 40,
              (reportDigest + sourceRevision).allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              let binding = projectLead(for: lead.projectID), binding.sessionID == lead.sessionID,
              binding.accountID == lead.accountID, binding.threadID == lead.threadID,
              packages.count == 1, let package = packages.first,
              let reference = package.sourceReferences.first(where: { $0.hasPrefix("native-goal:") }),
              package.sourceReferences.filter({ $0.hasPrefix("native-goal:") }).count == 1,
              let index = state.tasks.firstIndex(where: {
                  !$0.isArchived && reference == "native-goal:\($0.id.rawValue)/\(goalCreatedAt)"
              }),
              let parent = state.tasks.first(where: { $0.id == package.parentTaskID && !$0.isArchived }),
              deliveredLeadHandbackSession(parent.responsibleSession, matches: lead),
              package.parentTaskID != state.tasks[index].id
        else { return nil }
        let task = state.tasks[index]
        guard task.source.kind == .nativeGoal, task.source.nativeGoalCreatedAt == goalCreatedAt,
              task.source.goal == objective, task.snapshot.blocker == nil,
              let responsible = task.responsibleSession,
              responsible.sessionID == origin.sessionID, responsible.accountID == origin.accountID,
              responsible.projectID == origin.projectID, responsible.threadID == origin.threadID,
              completionBlocker(for: task.id) == nil
        else { return nil }
        return index
    }

    private func deliveredLeadHandbackSession(
        _ actual: OrchestrationSessionIdentity?, matches expected: OrchestrationSessionIdentity,
    ) -> Bool {
        actual?.accountID == expected.accountID && actual?.projectID == expected.projectID
            && actual?.sessionID == expected.sessionID && actual?.threadID == expected.threadID
    }
}
