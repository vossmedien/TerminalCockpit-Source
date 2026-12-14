import AutomationDomain
import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// Live workspace context for `InboxHygiene`, stopped-project board filtering and stale delegation approval
/// cleanup (TC#320). Kept separate from `CockpitInboxDecisions.swift` to stay within the file-size gate.
extension CockpitRootView {
    func runInboxHygiene(now: Date = Date()) async {
        guard let automation else { return }
        if let last = CockpitInboxHygieneClock.lastRun,
           now.timeIntervalSince(last) < CockpitInboxHygieneClock.interval {
            return
        }
        CockpitInboxHygieneClock.lastRun = now
        await pruneSettledDelegationApprovals()
        let context = await inboxHygieneContext(now: now)
        Self.pruneObsoleteCompletions(context: context, now: now)
        do {
            let report = try await automation.inboxProjection.persistence.applyInboxHygiene(now: now, context: context)
            if !report.isEmpty {
                CockpitOrchestrationLog.logger.notice("""
                inbox hygiene archived \(report.archived, privacy: .public) superseded \
                \(report.superseded, privacy: .public) grouped \(report.grouped, privacy: .public)
                """)
                automation.inboxProjection.invalidate()
                await automation.inbox.refresh(now: now)
            }
        } catch {
            CockpitOrchestrationLog.logger.error("inbox hygiene failed")
        }
    }

    /// Removes pending delegation Ja/Nein approvals whose delegation receipt already reached a terminal state.
    func pruneSettledDelegationApprovals(inbox: DelegationInbox = .standard) async {
        let pending = CockpitWorkerLinks.shared.approvals
        guard !pending.isEmpty else { return }
        let ids = pending.map(\.id)
        let settled = await Task.detached(priority: .utility) {
            Set(ids.filter { id in
                guard let receipt = inbox.externalReceipt(id: id) else { return false }
                return [.declined, .ended, .reported, .failedStart].contains(receipt.state)
                    || receipt.supersededBy != nil
            })
        }.value
        for id in settled {
            _ = CockpitWorkerLinks.shared.takeApproval(id)
        }
    }

    /// Live workspace facts for `InboxHygiene`: stopped projects/sessions, active desk questions,
    /// overdue board keys, pending delegation report filenames and active orchestration work packages.
    func inboxHygieneContext(now: Date) async -> InboxHygieneContext {
        let latch = CockpitScopeStopLatch.shared
        let stoppedProjects: Set<ProjectID> = latch.loadFailed ? [] : latch.state.projects
        let stoppedSessions: Set<SessionID> = latch.loadFailed ? [] : latch.state.sessions
        let liveQuestionIDs: Set<String>? = if didBootstrapWorkspace, questionCenter.closures.didRestore {
            Set((questionCenter.desk + questionCenter.shownOrSnoozed).compactMap { question -> String? in
                guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }),
                      !scopeStopped(session),
                      let occurrence = inboxQuestionOccurrence(question) else { return nil }
                return CockpitInboxProjection.questionEventID(occurrence)
            })
        } else {
            nil
        }
        let boardSource = CockpitBoardOverviewSource.shared
        let activeOverdueBoardKeys: Set<String>? = if boardSource.isConnected, !boardSource.readFailed,
                                                      boardSource.fetchedAt != nil {
            Set(BoardReadyEscalation.overdue(boardSource.entries.map(\.item), now: now)
                .map(CockpitBoardHousekeeping.escalationKey))
        } else {
            nil
        }
        let pendingReportFiles = await Task.detached(priority: .utility) {
            Set(DelegationInbox.standard.pendingReports().map(\.id))
        }.value
        let activeWorkPackages: Set<OrchestrationWorkPackageID>? = orchestration.map { controller in
            Set(controller.state.workPackages.filter { $0.status != .cancelled }.map(\.id))
        }
        let retained = retainedEntrySessionIDs
        return await InboxHygieneContext(
            stoppedProjects: stoppedProjects,
            stoppedSessions: stoppedSessions,
            activeSessions: retained,
            runningSessions: retained.map { $0.filter(hygieneCountsAsRunning) },
            heldStallEvents: CockpitStallGuard.heldNow(),
            liveQuestionEventIDs: liveQuestionIDs,
            activeOverdueBoardKeys: activeOverdueBoardKeys,
            activeStuckReportFiles: pendingReportFiles,
            activeWorkPackageIDs: activeWorkPackages,
        )
    }

    /// A process that runs, rests to wake for its next input or is being reopened right now (TC#346): an open
    /// tile without any of these is stopped, and its stall entries leave the user's inbox for the lead.
    func hygieneCountsAsRunning(_ id: SessionID) -> Bool {
        runtimeStore.runtime(for: id)?.lifecycle.isRunning == true
            || CockpitResourceComposition.shared.sleeps[id] != nil
            || CockpitSessionReopenControl.openingTargets[id] != nil
    }

    /// Drops already-resolved or expired operational notices from the in-memory completion feed so the
    /// next projection pass does not keep re-carrying them.
    static func pruneObsoleteCompletions(context: InboxHygieneContext, now: Date) {
        let managed = CockpitFinishedWork.completions.map { InboxItem(event: $0, disposition: .init(eventID: $0.id)) }
        let plan = InboxHygiene.plan(managed, now: now, context: context)
        guard !plan.archive.isEmpty else { return }
        CockpitFinishedWork.completions.removeAll { event in
            plan.archive.contains(event.id) && (
                event.isExpiredDeliveryFailure || event.id.hasPrefix("board-ready-overdue|")
                    || event.id.hasPrefix("worker-report-stuck|")
            )
        }
    }

    /// Lowercased project names and `owner/repo` slugs for projects deliberately stopped by the user.
    func stoppedBoardTargets() -> Set<String> {
        let latch = CockpitScopeStopLatch.shared
        guard !latch.loadFailed, !latch.state.projects.isEmpty else { return [] }
        let stopped = latch.state.projects
        var targets: Set<String> = []
        for project in projectController.projects where stopped.contains(project.id) {
            targets.insert(project.name.lowercased())
            let folderName = URL(fileURLWithPath: project.canonicalPath).lastPathComponent.lowercased()
            if !folderName.isEmpty {
                targets.insert(folderName)
            }
            if let slug = CockpitBoardStart.originURL(ofFolder: project.canonicalPath)
                .flatMap(CockpitBoardStart.slug(ofRemote:)) {
                targets.insert(slug.lowercased())
            }
        }
        return targets
    }

    /// Keeps only valid active decisions for publication: excludes expired delivery notices, entries of
    /// deliberately stopped projects/sessions and dead non-answerable questions once the desk is restored.
    static func activePublishedDecisions(
        _ entries: [InboxDecisionEntry],
        stoppedProjects: Set<ProjectID>,
        stoppedSessions: Set<SessionID>,
        requireAnswerableQuestions: Bool,
    ) -> [InboxDecisionEntry] {
        let stoppedProjectKeys = Set(stoppedProjects.map { $0.rawValue.uuidString.lowercased() })
        let stoppedSessionKeys = Set(stoppedSessions.map { $0.rawValue.uuidString.lowercased() })
        return entries.filter { entry in
            if InboxOpenSet.isExpiredNotice(entry) {
                return false
            }
            if let projectID = entry.projectID?.lowercased(), stoppedProjectKeys.contains(projectID) {
                return false
            }
            if let sessionID = entry.sessionID?.lowercased(), stoppedSessionKeys.contains(sessionID) {
                return false
            }
            if requireAnswerableQuestions, entry.kind == InboxOpenSet.questionKind, !entry.answerable {
                return false
            }
            return true
        }
    }
}

extension CockpitStallGuard {
    /// Held entries as stored, plus those the running sweep publishes before it saves its ledger.
    @MainActor static func heldNow() async -> Set<String>? {
        await Task.detached(priority: .utility) { heldEvents() }.value.map { $0.union(publishing) }
    }

    /// The stall entries the guard keeps in the user's inbox itself; hygiene leaves those to it (TC#346).
    /// Nil when the ledger cannot be read: unknown, so hygiene archives none of them by the running rule.
    nonisolated static func heldEvents(from file: URL = CockpitStallGuardLedger.standardFile) -> Set<String>? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(CockpitStallGuardLedger.self, from: data)).map { Set($0.openEvents) }
    }
}
