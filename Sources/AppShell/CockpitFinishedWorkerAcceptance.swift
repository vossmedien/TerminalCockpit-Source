import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

@MainActor
struct WorkerClosureContract {
    let acceptedRevision: String
    let createdAt: Int64?
    let objective: String
    let acceptedChildren: Set<SessionID>
    let records: [NativeInstructionRecord]
    let liveIsCurrent: () -> Bool
    let matchesGoal: (CodexThreadGoalSnapshot) -> Bool

    /// Old accepted launches and reports need not occupy the UI's bounded projection.
    /// Renew the captured durable records, then check every live fence after the awaits.
    func isCurrent(
        read: @MainActor (String) async throws -> NativeInstructionRecord? = {
            try await NativeInstructionJournal.shared.lookup($0)
        },
    ) async -> Bool {
        for record in records {
            guard let current = try? await read(record.receipt.intentID), current == record else {
                return false
            }
        }
        return liveIsCurrent()
    }
}

extension CockpitFinishedWorkerClosure {
    @MainActor static func presentationMarker(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?, workAccepted: Bool = false,
    ) -> String? {
        let accepted = workAccepted || link.accepted == true
            || acceptedPresentation(session)?.delegationID == link.delegationID
        guard accepted, link.reported, link.outcome == .success, let reportedAt = link.reportedAt,
              CockpitWorkerRetirement.goalPermitsClosure(goal?.state, accepted: link.accepted == true),
              let thread = session.threadID else { return nil }
        return "worker-complete|\(session.id)|\(session.accountID)|\(thread)|\(link.delegationID)|"
            + "\(reportedAt.timeIntervalSince1970)|\(goal?.native?.createdAt.map(String.init) ?? "")"
    }

    @MainActor static func acceptedPresentation(_ session: WorkspaceSession) -> LeadHandbackReceipt? {
        let own = CockpitLeadHandbackObservation.receipts.filter { $0.origin.identity.sessionID == session.id }
        guard !own.isEmpty, own.allSatisfy({ $0.decision?.outcome == .accepted }) else { return nil }
        return own.last { receipt in
            receipt.origin.identity.accountID == session.accountID
                && receipt.origin.identity.threadID == session.threadID
                && receipt.origin.identity.projectID == session.projectID
                && receipt.origin.workingDirectory == session.path
                && receipt.reportedOutcome == .success
        }
    }
}

extension CockpitRootView {
    /// The existing verifier checks only this worker's own task graph, never its lead's other work.
    /// The returned revision binds that acceptance to the final clean/pushed check after idle verification.
    func workerAcceptanceCheck(
        _ session: WorkspaceSession, link: WorkerLink,
    ) async throws -> (revision: String, isCurrent: () -> Bool, records: [NativeInstructionRecord])? {
        let service = GitWorkspaceService(executor: CockpitGitWorkspace.executor)
        let directory = URL(fileURLWithPath: session.path)
        guard let checkout = try? await service.inspect(directory), checkout.isClean,
              checkout.branch == link.branch else { return nil }
        if let receipt = CockpitFinishedWorkerClosure.acceptedPresentation(session),
           receipt.delegationID == link.delegationID,
           receipt.acceptsPresentation(of: receipt.origin.identity, revision: checkout.head) {
            return (checkout.head, {
                CockpitWorkerLinks.shared.links[session.id] == link
                    && CockpitFinishedWorkerClosure.acceptedPresentation(session) == receipt
            }, [])
        }
        if link.accepted == true {
            let evidence = await GitParallelWork.evidence(
                in: URL(fileURLWithPath: session.path), executor: CockpitGitWorkspace.executor,
                againstPrimaryCheckout: true,
            )
            var current = CockpitFinishedWorkerClosure.gitAcceptanceIsCurrent(link, evidence: evidence)
            if !current,
               let project = link.projectID.flatMap({ id in projectController.projects.first { $0.id == id } }) {
                // Integrated through another worktree or pushed: the canonical HEAD may lag behind.
                current = await workerAcceptanceByIntegration(session.id, link: link, project: project)
            }
            guard current, await (try? service.inspect(directory)) == checkout else { return nil }
            return (checkout.head, { CockpitWorkerLinks.shared.links[session.id] == link }, [])
        }
        guard let controller = orchestration, let intentID = link.handoff?.intentID,
              let record = try await NativeInstructionJournal.shared.lookup(intentID),
              record.receipt.target.sessionID == session.id,
              let ownTask = record.workDraft?.parentTaskID,
              controller.state.tasks.first(where: { $0.id == ownTask })?.responsibleSession?.sessionID == session.id
        else { return nil }
        let observed = controller.state
        guard try await controller.persistedInstructionWorkAcceptance(record),
              await (try? service.inspect(directory)) == checkout else { return nil }
        return (checkout.head, {
            orchestration === controller && CockpitWorkerLinks.shared.links[session.id] == link
                && controller.instructionWorkAcceptanceIsCurrent(record, observed: observed)
        }, [record])
    }

    /// The existing handback retains the report's exact file name after its inbox file was consumed.
    func finishedWorkerReport(
        _ session: WorkspaceSession, link: WorkerLink, launch: NativeInstructionReceipt,
    ) async throws -> NativeInstructionRecord? {
        let recorded = CockpitLeadHandbackObservation.receipts.filter {
            $0.delegationID == link.delegationID && $0.origin.identity.sessionID == session.id
        }.map { "worker-report:" + $0.reportFile }
        let legacy = NativeInstructionJournal.shared.records.values.filter {
            $0.receipt.authorizationScope == "worker-report"
                && (try? Self.workerReportHandoff($0.receipt.authorizationID)) == launch.intentID
        }.map(\.receipt.intentID)
        try await CockpitSessionProjectMoveControl.loadProjection()
        for intent in Set(recorded + legacy).sorted() {
            guard let record = try await NativeInstructionJournal.shared.lookup(intent),
                  finishedWorkerReportWasReceived(session, link: link, record: record, launch: launch) else { continue }
            return record
        }
        return nil
    }

    func finishedWorkerReportWasReceived(
        _ session: WorkspaceSession, link: WorkerLink, record: NativeInstructionRecord,
        launch: NativeInstructionReceipt,
    ) -> Bool {
        // The parent received it in the conversation it had then, whatever it moved to since.
        guard CockpitFinishedWorkerClosure.reportWasReceived(record.receipt),
              let authority = try? verifiedWorkerReportAuthority(record, launch: launch, logging: false)
        else { return false }
        return authority.target.matches(session) && authority.delegationID == link.delegationID
            && authority.source.sessionID == link.parent
    }
}
