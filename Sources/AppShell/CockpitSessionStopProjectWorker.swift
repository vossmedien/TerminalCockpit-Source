import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Its link says it reported, or, unlinked (a board or other external start has no parent), its
    /// delegation holds the original report.
    func workerReported(
        _ worker: SessionID, links: [SessionID: WorkerLink],
        externalLinks: [SessionID: ExternalWorkerLink] = CockpitWorkerLinks.shared.externalLinks,
        inbox: DelegationInbox = .standard,
    ) -> Bool {
        if let link = links[worker] {
            return link.reported || CockpitDelegationTerminalOutcome.hasOriginalReport(link.delegationID, in: inbox)
        }
        if let external = externalLinks[worker],
           CockpitDelegationTerminalOutcome.hasOriginalReport(external.delegationID, in: inbox) {
            return true
        }
        return CockpitOrchestratorWorkers.all().contains { id, record in
            record.tile == worker.rawValue && CockpitDelegationTerminalOutcome.hasOriginalReport(id, in: inbox)
        }
    }

    func projectLeadOfReportedWorker(
        _ target: WorkspaceSession, inbox: DelegationInbox = .standard,
    ) async -> SessionID? {
        guard let lead = orchestration?.state.settings.projectLeads?.first(where: {
            $0.projectID == target.projectID
        })?.sessionID, let observation = try? await inbox.completionObservation() else { return nil }
        let tile = target.id.rawValue.uuidString.lowercased(), project = target.projectID.rawValue.uuidString
        return observation.reportedReceipts.contains {
            $0.sessionID?.lowercased() == tile && $0.projectID?.lowercased() == project.lowercased()
        } ? lead : nil
    }

    static func lacksUnlinkedEndReport(
        _ worker: SessionID, links: [SessionID: WorkerLink], inbox: DelegationInbox = .standard,
    ) -> Bool {
        guard links[worker] == nil else { return false }
        return CockpitOrchestratorWorkers.all().contains { id, record in
            record.tile == worker.rawValue && record.isChat != true
                && !CockpitDelegationTerminalOutcome.hasOriginalReport(id, in: inbox)
        }
    }

    static func normalizedThreadID(_ threadID: String?) -> String? {
        threadID.flatMap { $0.isEmpty ? nil : $0 }
    }

    func mayCloseSessionStopTarget(
        _ target: WorkspaceSession, source: SessionID, projectLead: SessionID?, reportedReceipt: Bool,
    ) async -> Bool {
        let links = CockpitWorkerLinks.shared.links, stopped = restsStopped(target)
        if Self.mayCloseOwnWorker(target.id, source: source, links: links, stopped: stopped) {
            return true
        }
        guard projectLead == source else { return false }
        var finished = stopped || reportedReceipt || workerReported(target.id, links: links)
        if !finished {
            finished = await projectLeadOfReportedWorker(target) == source
        }
        return Self.mayCloseProjectWorker(target.id, source: source, projectLead: projectLead, finished: finished)
    }

    func projectLeadOfProjectWorker(
        _ target: WorkspaceSession,
        externalLinks: [SessionID: ExternalWorkerLink] = CockpitWorkerLinks.shared.externalLinks,
        records: [String: NativeInstructionRecord] = NativeInstructionJournal.shared.records,
    ) -> SessionID? {
        if let lead = projectLeadOfWorker(target) {
            return lead
        }
        guard let lead = orchestration?.state.settings.projectLeads?.first(where: {
            $0.projectID == target.projectID
        })?.sessionID, lead != target.id else { return nil }
        if externalLinks[target.id]?.projectID == target.projectID {
            return lead
        }
        let isJournalWorker = records.values.contains { record in
            let receipt = record.receipt
            return receipt.launchPlan != nil
                && receipt.authorizationScope != ProjectLeadAssignment.instructionScope
                && receipt.target.sessionID == target.id
                && receipt.target.projectID == target.projectID
        }
        return isJournalWorker ? lead : nil
    }

    static func mayCloseProjectWorker(
        _ target: SessionID, source: SessionID, projectLead: SessionID?, finished: Bool,
    ) -> Bool {
        target != source && projectLead == source && finished
    }
}
