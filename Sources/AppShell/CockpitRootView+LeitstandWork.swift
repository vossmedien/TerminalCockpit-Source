import BoardFeature
import CompanionAPI
import CoreDomain
import Foundation
import LeitstandFeature
import OrchestrationFeature
import PersistenceAPI
import UsageFeature

/// App state as rows of the web dashboard (ADR 0064): thin wiring to `LeitstandSyncService` row mappers.
extension CockpitRootView {
    /// Everything that waits for the user, as the iPhone lists it: session questions, one card per dialog,
    /// and the board's "Wartet auf dich" and "Bitte prüfen".
    func leitstandQuestionRows(now: Date) -> [LeitstandQuestionRow] {
        let titles = Dictionary(
            CockpitBoardOverviewSource.shared.entries.map { ($0.item.reference, $0.item.title) },
            uniquingKeysWith: { first, _ in first },
        )
        let entries = CockpitInboxHygieneClock.lastPublished ?? []
        let listed = Set(entries.map(\.eventID))
        let shortIDs = Self.publishedShortIDsByEventID(entries)
        return companionQuestions(now: now, shortIDs: shortIDs).map { question in
            var row = LeitstandSyncService.questionRow(question, titles: titles)
            // TC#179: the decision this row is, so the web and `cockpit_inbox_decisions` compare by ID.
            if question.boardIssue != nil {
                row.eventID = listed.contains(question.questionID) ? question.questionID : nil
            } else if let asked = questionCenter.question(id: question.questionID) {
                row.eventID = Self.leitstandEventID(
                    inbox: inboxQuestionOccurrence(asked).map(CockpitInboxProjection.questionEventID),
                    tile: CockpitInboxTileDialog.eventPrefix + CockpitInboxTileDialog.Kind.question.rawValue
                        + "|" + asked.id,
                    listed: listed,
                )
            }
            // TC#226 / TC#236: bind Q<n> strictly to the published eventID (nil when unpublished).
            row.shortID = row.eventID.flatMap { shortIDs[$0] }
            return row
        }
    }

    static func leitstandQuestionRow(
        _ question: CompanionQuestion, titles: [BoardIssueReference: String],
    ) -> LeitstandQuestionRow {
        LeitstandSyncService.questionRow(question, titles: titles)
    }

    static func leitstandReference(_ text: String) -> BoardIssueReference? {
        LeitstandSyncService.reference(text)
    }

    /// The open columns and what was done in the last seven days, plus one row about the board itself.
    func leitstandBoardRows(now: Date) -> [any LeitstandRow] {
        let source = CockpitBoardOverviewSource.shared
        let lanes = BoardOverview.lanes(source.leitstandEntries, now: now)
        let stopped = CockpitGlobalStopPolicy.shared.isStopped, limits = CockpitBoardWIPLimitStore.load()
        let issues: [any LeitstandRow] = lanes.flatMap { $0.columns.flatMap(\.entries) + $0.recentlyDone }
            .map { entry in
                LeitstandSyncService.boardRow(entry, startHold: Self.leitstandStartHold(
                    entry, among: source.entries, stopped: stopped,
                    projectStopped: isBoardRepositoryStopped(entry.item.reference.repository), limits: limits,
                ))
            }
        return issues + [LeitstandSyncService.boardState(source, lanes: lanes)]
    }

    static func leitstandBoardRow(_ entry: BoardOverviewEntry, startHold: String? = nil) -> LeitstandBoardRow {
        LeitstandSyncService.boardRow(entry, startHold: startHold)
    }

    static func leitstandColumn(_ column: BoardColumn) -> LeitstandBoardColumn {
        LeitstandSyncService.boardColumn(column)
    }

    static func leitstandStageNote(_ item: BoardItem) -> String? {
        LeitstandSyncService.stageNote(item)
    }

    static var leitstandEvidenceKeys: [String] {
        LeitstandSyncService.evidenceKeys
    }

    /// The open orders of the default list; accepted and archived ones and sessions without an order stay
    /// on the Mac.
    func leitstandTaskRows() -> [LeitstandTaskRow] {
        guard let orchestration else { return [] }
        let context = WorkflowPortfolioContext(
            projects: projectController.projects, sessions: workspaceSessions,
            present: didBootstrapWorkspace ? presentSessionIDs() : nil,
            coordinatorThread: orchestration.state.settings.orchestratorThreadID,
        )
        return leitstandListedTasks(context)
            .map { LeitstandSyncService.taskRow($0, projects: context.projectNames($0)) }
    }

    /// The tasks the dashboard lists: what the native list showed by default (scope "Aufträge"), so no
    /// bare session assignment (`cockpit_tasks` hides those too). Its commands reach these and no other.
    func leitstandListedTasks(_ context: WorkflowPortfolioContext? = nil) -> [WorkflowTaskProjection] {
        guard let orchestration else { return [] }
        let context = context ?? WorkflowPortfolioContext(
            projects: projectController.projects, sessions: workspaceSessions,
            present: didBootstrapWorkspace ? presentSessionIDs() : nil,
            coordinatorThread: orchestration.state.settings.orchestratorThreadID,
        )
        return WorkflowTaskProjectionMemo.make(state: orchestration.state)
            .filter { ![.accepted, .archived].contains($0.phase) && $0.hasOrder && context.isListedByDefault($0) }
    }

    /// What runs or waits behind the tiles, grouped by the session that owns it.
    func leitstandActivityRows(facts: CockpitSessionPresentationFacts) -> [LeitstandActivityRow] {
        workerActivityEntries(statuses: facts.statuses, background: facts.background)
            .filter { WorkerActivity.Filter.current.admits($0.status) }
            .compactMap { entry in
                guard let owner = windowRegistry.hotSession(for: entry.parentID ?? entry.sessionID) else { return nil }
                var row = LeitstandActivityRow(
                    id: entry.id, project: owner.project, sessionID: Self.leitstandID(owner.id),
                    session: owner.session, kind: LeitstandSyncService.activityKind(entry.kind),
                    title: Self.leitstandText(entry.title, limit: 200), state: entry.status.title,
                )
                row.since = entry.startedAt
                row.detail = entry.detail.isEmpty ? nil : Self.leitstandText(entry.detail, limit: 300)
                return row
            }
    }

    func leitstandUsageRows(now: Date) -> [LeitstandUsageRow] {
        let bridge = CockpitUsageBridge.shared
        let providers = Dictionary(
            accountInsightEntries(now: now).map { ($0.id, $0.provider) }, uniquingKeysWith: { first, _ in first },
        )
        return bridge.allRows.map { account in
            let id = account.account.id.rawValue.uuidString.lowercased()
            let windows = account.state.snapshot.map { LeitstandSyncService.usageWindows($0, now: now) } ?? []
            var row = LeitstandUsageRow(
                id: id, account: account.account.alias, provider: providers[id] ?? "", windows: windows,
                inUse: bridge.activeAccountIDs.contains(account.account.id),
            )
            row.limited = windows.contains { $0.remaining <= 0 } ? true : nil
            return row
        }
    }

    static func leitstandCompletionRow(_ record: WorkerCompletionRecord) -> LeitstandCompletionRow {
        LeitstandSyncService.completionRow(record)
    }
}

extension CockpitBoardOverviewSource {
    /// TC#344: share the pulse's bounded, local delivery proof with the read-only dashboard.
    /// Never persist it in the board listing, use it for verdicts or keep it after invalidation.
    var leitstandEntries: [BoardOverviewEntry] {
        guard let boardID = CockpitBoardComposition.shared.evidenceBoardID else { return entries }
        return Self.projectDeliveries(entries, boardID: boardID, proofs: CockpitBoardPulse.shared.deliveryProofs)
    }

    static func projectDeliveries(
        _ entries: [BoardOverviewEntry], boardID: UUID,
        proofs: [CockpitBoardPulse.DeliveryProofKey: CockpitBoardPulse.DeliveryProof],
    ) -> [BoardOverviewEntry] {
        guard !proofs.isEmpty else { return entries }
        let byReference = Dictionary(grouping: proofs.keys.filter { $0.boardID == boardID }, by: \.reference)
        return entries.map { entry in
            let item = entry.item
            guard item.column == .umgesetzt, !item.isClosed,
                  let keys = byReference[item.reference], keys.count == 1, let key = keys.first,
                  key.itemRevision == item.revision, key.candidate == item.candidate,
                  key.binding == item.binding?.delegationID, key.session == item.binding?.sessionID,
                  key.recordedDelivery == item.deliveredIn,
                  case let .delivered(proof) = proofs[key], let label = proof.deliveredIn,
                  label == key.deliveredRevision || label == key.recordedDelivery,
                  proof.hasE2EForCurrentCandidate, proof.mergedToRemoteDefault,
                  let candidate = proof.currentCandidate else { return entry }
            // The board can still name the worker's commit after the lead verified a later integrated revision.
            let included = item.binding == nil ? nil : proof.includedBoundCandidate
            let current = entry.evidence?.currentCandidate
            guard item.candidate == nil || item.candidate == candidate || item.candidate == included,
                  current == nil || current == candidate || current == included else { return entry }
            var projected = entry
            var evidence = entry.evidence ?? BoardEvidence()
            evidence.currentCandidate = candidate
            evidence.deliveredIn = label == key.deliveredRevision ? String(label.prefix(12)) : label
            evidence.mergedToRemoteDefault = true
            evidence.e2eCandidate = candidate
            evidence.requiredStagesProven = proof.requiredStagesProven
                || (item.binding == nil && evidence.requiredStagesProven)
            projected.evidence = evidence
            return projected
        }
    }
}
