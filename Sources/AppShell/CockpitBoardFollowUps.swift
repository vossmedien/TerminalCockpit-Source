import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter

/// TC#344: follow-up steps a worker's report names (`Folgeschritt: … | wenn: …`) become board tickets with their
/// trigger condition, and the board slot starts each one itself once its condition holds (`BoardFollowUpService`).
/// The report's commit adds them to a ledger kept over restarts; the slot's full pass works it. A reachability
/// condition is probed by `BoardFollowUpReachability` (read-only, no cookies, no credentials).
@MainActor
enum CockpitBoardFollowUps {
    static let ledgerKey = "board.followUps"

    static func load(_ defaults: UserDefaults = .cockpit) -> BoardFollowUpLedger {
        defaults.data(forKey: ledgerKey).flatMap { try? JSONDecoder().decode(BoardFollowUpLedger.self, from: $0) }
            ?? BoardFollowUpLedger()
    }

    static func save(_ ledger: BoardFollowUpLedger, _ defaults: UserDefaults = .cockpit) {
        defaults.set(try? JSONEncoder().encode(ledger), forKey: ledgerKey)
    }

    /// The report's follow-ups for `project`, at most `BoardFollowUps.perReport`; a bare `#12` refers to the
    /// project's board repository.
    static func followUps(
        of report: DelegationReport, project: ProjectID, repository: String?, ownedFiles: [String], now: Date,
    ) -> [BoardFollowUp] {
        BoardFollowUps.parse([report.summary, report.nextStep ?? ""], repository: repository).map { step in
            BoardFollowUp(
                delegationID: report.delegationID, projectID: project.rawValue.uuidString.lowercased(),
                title: step.title, condition: step.condition,
                ownedFiles: step.files.isEmpty ? ownedFiles : step.files, createdAt: now, namedFiles: step.files,
            )
        }
    }

    /// Saves a pass's ledger without losing steps a report added while the pass awaited the board or the network.
    static func save(merging ledger: BoardFollowUpLedger, snapshot: Set<String>) {
        save(ledger.merged(into: load(), snapshot: snapshot))
    }
}

extension CockpitBoardRepositorySync {
    /// The board repository of a registered project, from the last mapping; nil before it or off the board.
    func cachedRepository(for project: ProjectID) -> String? {
        mapped?.projects.first { $0.project.id == project }?.repository
    }
}

extension CockpitRootView {
    /// After a report's commit: its follow-up steps join the ledger once (a repeated report adds nothing).
    func noteReportFollowUps(_ report: DelegationReport, in inbox: DelegationInbox, now: Date = Date()) {
        guard report.summary.lowercased().contains(BoardFollowUps.linePrefix)
            || report.nextStep?.lowercased().contains(BoardFollowUps.linePrefix) == true else { return }
        let links = CockpitWorkerLinks.shared
        var project: ProjectID?, files: [String] = []
        if let worker = links.worker(for: report.delegationID), let link = links.links[worker] {
            project = link.projectID
            files = link.contract?.ownedFiles ?? []
        } else if let link = links.externalLinks.values.first(where: { $0.delegationID == report.delegationID }) {
            project = link.projectID
            files = link.ownedFiles ?? []
        }
        if project == nil, let receipt = inbox.agentReceipt(id: report.delegationID) {
            project = externalReportProject(receipt)
        }
        guard let project else { return }
        let steps = CockpitBoardFollowUps.followUps(
            of: report, project: project,
            repository: CockpitBoardRepositorySync.shared.cachedRepository(for: project), ownedFiles: files, now: now,
        )
        guard !steps.isEmpty else { return }
        var ledger = CockpitBoardFollowUps.load()
        let added = steps.count { ledger.add($0) }
        CockpitBoardFollowUps.save(ledger)
        CockpitOrchestrationLog.logger.notice(
            "board follow-ups: \(added, privacy: .public) from \(report.delegationID, privacy: .public)",
        )
    }

    /// One pass of the board slot: create, check, fire and start (TC#344). Not under STOP; a stopped project's
    /// follow-ups wait.
    func runBoardFollowUps(items: [BoardItem], projects: [CockpitBoardProject], adapter: GitHubBoardAdapter) async {
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return }
        var ledger = CockpitBoardFollowUps.load()
        guard !ledger.entries.isEmpty else { return }
        let snapshot = Set(ledger.entries.keys)
        let repositories = Dictionary(
            projects.map { ($0.project.id.rawValue.uuidString.lowercased(), $0.repository) },
            uniquingKeysWith: { first, _ in first },
        )
        let repository: (String) -> String? = { project in
            repositories[project].flatMap { self.isBoardRepositoryStopped($0) ? nil : $0 }
        }
        // TC#414: lead decisions, status upkeep, steps waiting on an open ticket and covered steps never become
        // a ticket. A held step skips the service this pass and stays in the store (outside its snapshot).
        let triage = await BoardFollowUpTriage.run(
            &ledger, items: items, repository: repository, board: adapter, now: Date(),
            body: { try? await adapter.body(of: $0) },
            note: { self.noteFollowUpLead($0, text: $1) },
            checkpoint: { CockpitBoardFollowUps.save(merging: $0, snapshot: snapshot) },
        )
        var pass = ledger
        triage.held.forEach { pass.remove($0) }
        let serviceSnapshot = snapshot.subtracting(triage.held)
        let events = await BoardFollowUpService(board: adapter).run(
            &pass, items: items, repository: repository,
            reachable: { await BoardFollowUpReachability.probe($0) },
            start: { reference in await self.startFollowUp(reference) },
            now: Date(),
            checkpoint: { CockpitBoardFollowUps.save(merging: $0, snapshot: serviceSnapshot) },
        )
        for key in triage.held {
            if let held = ledger.entries[key] {
                pass.update(held)
            }
        }
        ledger = pass
        CockpitBoardFollowUps.save(merging: ledger, snapshot: snapshot)
        for event in triage.events + events {
            CockpitOrchestrationLog.logger.notice("board follow-up: \(event, privacy: .public)")
        }
    }

    /// TC#414: a follow-up step that became no ticket goes to its project's lead over the session channel; false
    /// without a bound lead (the step is held and tried again).
    private func noteFollowUpLead(_ followUp: BoardFollowUp, text: String) -> Bool {
        guard let uuid = UUID(uuidString: followUp.projectID),
              let lead = orchestration?.projectLead(for: ProjectID(rawValue: uuid)).flatMap(projectLeadSession)
        else {
            CockpitOrchestrationLog.logger.notice(
                "board follow-up of \(followUp.delegationID, privacy: .public): no lead for its note",
            )
            return false
        }
        CockpitWorkerLinks.shared.queue(text, for: lead.id, sender: .cockpit)
        return true
    }

    /// The start button's own path once the listing shows the ticket in „Bereit“; nil until it does.
    private func startFollowUp(_ reference: BoardIssueReference) async -> Bool? {
        guard let entry = CockpitBoardOverviewSource.shared.entries.first(where: {
            $0.item.reference == reference && $0.item.column == .bereit
        }) else { return nil } // the slot's next full pass refreshes the listing
        return switch await startBoardIssue(entry) {
        case .started, .alreadyRunning: true
        case .refused: false
        }
    }
}
