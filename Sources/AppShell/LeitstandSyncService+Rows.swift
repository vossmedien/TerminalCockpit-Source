import BoardFeature
import CompanionAPI
import CoreDomain
import Foundation
import LeitstandFeature
import OrchestrationFeature
import PersistenceAPI
import UsageFeature

/// Pure row mappers for the web dashboard (ADR 0064), decoupled from `CockpitRootView`.
extension LeitstandSyncService {
    /// The wire names of the evidence links, in the order of `BoardEvidenceLink` (no reflection in a
    /// view type's file: `check-view-reflection-ratchet.py`).
    static let evidenceKeys = [
        "userWording", "briefing", "subIssues", "commits", "candidate", "e2eRecording", "reviewStages", "merge",
        "delivered", "userConfirmation",
    ]

    static func questionRow(
        _ question: CompanionQuestion, titles: [BoardIssueReference: String],
    ) -> LeitstandQuestionRow {
        let offersVerdict = question.offersBoardVerdict == true
        var row = LeitstandQuestionRow(
            id: question.questionID, project: question.project, kind: questionKind(question),
            text: CockpitRootView.leitstandText(question.text, limit: 4000), askedAt: question.askedAt,
            allowsFreeText: question.acceptsTextAnswer,
        )
        // A board card's session ID may be derived from its issue; only a session question names a session.
        row.sessionID = question.boardIssue == nil ? question.sessionID.uuidString.lowercased() : nil
        row.timeSensitive = question.isTimeSensitive ? true : nil
        row.choices = question.choices?.map { .init(number: $0.number, label: $0.label) }
        row.choicePrompt = question.choicePrompt
        row.page = question.pageKey
        // Protected ground and board decisions are answered at the Mac (ADR 0064, risks).
        row.macOnly = question.isSensitive == true || (question.route == .macOnly && !offersVerdict) ? true : nil
        row.issue = question.boardIssue.flatMap(reference).map {
            .init(repository: $0.repository, number: $0.number, title: titles[$0] ?? "")
        }
        row.shortID = question.shortID
        return row
    }

    private static func questionKind(_ question: CompanionQuestion) -> LeitstandQuestionKind {
        if question.boardIssue != nil {
            return question.offersBoardVerdict == true ? .pleaseCheck : .boardDecision
        }
        return switch question.kind {
        case .delegation: .approval
        case .dialog: .decision
        default: .question
        }
    }

    /// "owner/repo#12" as a reference.
    static func reference(_ text: String) -> BoardIssueReference? {
        let parts = text.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, let number = Int(parts[1]), number > 0 else { return nil }
        return BoardIssueReference(repository: String(parts[0]), number: number)
    }

    static func boardRow(_ entry: BoardOverviewEntry, startHold: String? = nil) -> LeitstandBoardRow {
        let item = entry.item
        let chain = BoardEvidenceChain.derive(entry)
        var row = LeitstandBoardRow(
            project: entry.project, repository: item.reference.repository, number: item.reference.number,
            title: item.title, column: boardColumn(item.column),
            labels: item.labels.sorted(), reviewRound: item.reviewRound,
            evidence: chain.steps.map {
                .init(
                    key: evidenceKeys[$0.link.rawValue], label: CockpitSituationTexts.link($0.link),
                    done: $0.state == .proven, detail: $0.detail,
                )
            },
        )
        row.changedAt = entry.changedAt
        row.complexity = item.complexity
        row.sessionID = item.binding?.sessionID.lowercased()
        row.occurrence = item.column == .bittePruefen ? CockpitBoardWaitingQuestions.questionID(entry) : nil
        row.nextStep = startHold ?? stageNote(item) ?? chain.next
            .map { CockpitSituationTexts.nextStep($0.link) }
        row.startHold = startHold
        row.stage = item.column == .umgesetzt ? "umgesetzt" : nil
        return row
    }

    /// The dashboard's column (TC#216). Web and iPhone do not know the new stages yet, so they show in the
    /// place of their predecessors ("Bitte prüfen", "Erledigt") and an older iPhone never meets a new word.
    static func boardColumn(_ column: BoardColumn) -> LeitstandBoardColumn {
        switch column {
        case .umgesetzt: .bitteBpruefen
        case .abgenommen: .erledigt
        default: LeitstandBoardColumn(rawValue: column.rawValue) ?? .eingang
        }
    }

    /// What tells the new stage and a foreign option apart in the row (TC#216).
    static func stageNote(_ item: BoardItem) -> String? {
        switch item.column {
        case .umgesetzt: "Umgesetzt – wartet auf Journey"
        case .unbekannt: "Unbekannte Status-Option „\(item.unknownStatus ?? item.column.rawValue)“ – im Board prüfen"
        default: nil
        }
    }

    static func boardState(
        _ source: CockpitBoardOverviewSource, lanes: [BoardLane],
    ) -> LeitstandBoardStateRow {
        let intake = CockpitBoardIntake.shared
        let limits = CockpitBoardWIPLimitStore.load()
        var row = LeitstandBoardStateRow(
            connected: source.isConnected, repositories: intake.projectRepositories,
            wip: lanes.map {
                .init(
                    project: $0.project, inProgress: $0.inProgress(idle: CockpitBoardSlotHolders.idle),
                    limit: limits.limit(forRepository: $0.repository),
                )
            },
            intakeWaiting: intake.waitingIntake.count,
        )
        row.problem = !source.isConnected ? .notConnected
            : source.tokenRejected ? .tokenRejected : source.rateLimited ? .rateLimited
            : source.readFailed ? .readFailed : nil
        row.rateLimitResetAt = row.problem == .rateLimited ? source.rateLimitResetAt : nil
        row.fetchedAt = source.fetchedAt
        row.intakeLastRunAt = intake.lastIntakeRunAt
        return row
    }

    static func taskRow(_ row: WorkflowTaskProjection, projects: [String]) -> LeitstandTaskRow {
        var task = LeitstandTaskRow(
            id: row.id.rawValue.uuidString.lowercased(), projects: projects,
            objective: CockpitRootView.leitstandText(row.task.source.goal),
            phase: LeitstandTaskPhase(rawValue: row.phase.rawValue) ?? .open,
            criteria: row.criteria.map {
                .init(id: $0.id, title: $0.definition.title, status: $0.status.title, done: $0.status == .passed)
            },
        )
        task.sessionID = row.owner.map { CockpitRootView.leitstandID($0.sessionID) }
        CockpitRootView.addLeitstandGate(of: row, to: &task)
        task.stalled = row.task.snapshot.goalStall.map {
            .init(
                since: $0.since,
                reason: row.task.snapshot.blocker?.summary
                    ?? String(localized: "Das Ziel kommt nicht voran.", bundle: .main),
            )
        }
        return task
    }

    static func activityKind(_ kind: WorkerActivity.Kind) -> LeitstandActivityKind {
        switch kind {
        case .worker: .worker
        case .process: .process
        case .subagent: .subagent
        }
    }

    static func usageWindows(
        _ snapshot: AccountUsageSnapshot, now: Date,
    ) -> [LeitstandUsageRow.Window] {
        let plain = [snapshot.primary, snapshot.secondary].compactMap(\.self).map { window in
            (label: windowLabel(window.durationMinutes), window: window)
        }
        let named = snapshot.extraWindows.map { (label: $0.label, window: $0.window) }
        return (plain + named).filter { $0.window.applies(at: now) }.map {
            .init(label: $0.label, remaining: $0.window.remainingPercent / 100, resetsAt: $0.window.resetsAt)
        }
    }

    private static func windowLabel(_ minutes: Int?) -> String {
        switch minutes {
        case 10080?: String(localized: "Woche", bundle: .main)
        case let minutes? where minutes >= 1440: String(localized: "\(minutes / 1440) Tage", bundle: .main)
        case let minutes?: String(localized: "\(max(1, minutes / 60)) Std.", bundle: .main)
        case nil: String(localized: "Kontingent", bundle: .main)
        }
    }

    static func completionRow(_ record: WorkerCompletionRecord) -> LeitstandCompletionRow {
        var row = LeitstandCompletionRow(
            id: record.id, project: record.project, title: CockpitRootView.leitstandText(record.title, limit: 200),
            result: record.result.rawValue,
        )
        row.acceptance = record.acceptance.map { CockpitRootView.leitstandText($0, limit: 200) }
        row.summary = record.summary.isEmpty ? nil : CockpitRootView.leitstandText(record.summary)
        row.nextStep = record.nextStep.map { CockpitRootView.leitstandText($0, limit: 300) }
        row.provider = record.provider
        row.model = record.model
        row.sessionID = record.sessionID.map(CockpitRootView.leitstandID)
        row.startedAt = record.startedAt
        row.endedAt = record.endedAt
        row.closedAt = record.closedAt
        return row
    }
}
