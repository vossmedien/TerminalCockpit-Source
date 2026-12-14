import BoardFeature
import CoreDomain
import Foundation
import LeitstandFeature
import OrchestrationFeature

/// Web commands that took over from the removed native views (ADR 0064 point 5): "Starten" of a ticket and
/// the quality gate of a workflow task. Each calls the function the Mac's own button and forms called.
extension CockpitRootView {
    /// The start waits up to 90 s for the worker's session, the relay 60 s for the answer: after 50 s the
    /// browser hears that the start is still under way instead of a timeout.
    func leitstandStart(_ issue: BoardIssueReference) async -> LeitstandCommandResult {
        guard let entry = CockpitBoardOverviewSource.shared.entries.first(where: { $0.item.reference == issue }) else {
            return Self.leitstandGone
        }
        let (outcomes, sink) = AsyncStream<CockpitBoardStartOutcome?>.makeStream()
        Task { await sink.yield(startBoardIssue(entry)) }
        Task {
            try? await Task.sleep(for: .seconds(50))
            sink.yield(nil)
        }
        var first: CockpitBoardStartOutcome?
        for await outcome in outcomes {
            first = outcome
            break
        }
        switch first {
        case .started:
            return .done
        case .alreadyRunning:
            return .rejected("already_processed", String(
                localized: "Für dieses Ticket läuft schon ein Start.", bundle: .main,
            ))
        case let .refused(reason):
            return .rejected("not_permitted", reason)
        case nil:
            // Not "done": the start may still be refused, and nobody would hear of it.
            return .failed("unclear_whether_ran", String(
                localized: "Der Start läuft noch. Das Ticket wandert nach „In Arbeit“, sobald die Session steht.",
                bundle: .main,
            ))
        }
    }

    /// The gate of a task as the dashboard shows and fills it (ADR 0048).
    static func addLeitstandGate(of row: WorkflowTaskProjection, to task: inout LeitstandTaskRow) {
        task.contract = row.contractRevision
        let required = Set(row.quality.requiredStages)
        task.stages = WorkflowStage.allCases.map {
            .init(
                id: $0.rawValue, title: $0.title, required: required.contains($0),
                done: row.hasCurrentEvidence(for: $0),
            )
        }
        task.acceptable = row.acceptanceBlockers.allSatisfy(\.isManualAcceptance)
        task.independentReview = row.quality.requiresIndependentReview ? true : nil
        task.document = row.documentPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        let reviews = row.packages.filter { $0.kind == .review }.map {
            LeitstandTaskRow.Review(
                id: $0.id.rawValue.uuidString.lowercased(), revision: $0.revision,
                title: leitstandText($0.title, limit: 200), status: leitstandReviewState($0.status),
                ready: $0.status == .resultSubmitted && $0.reviewContractRevision == row.contractRevision,
            )
        }
        task.reviews = reviews.isEmpty ? nil : reviews
    }

    private static func leitstandReviewState(_ status: OrchestrationWorkPackageStatus) -> String {
        switch status {
        case .planned: String(localized: "geplant", bundle: .main)
        case .working: String(localized: "läuft", bundle: .main)
        case .waiting, .blocked: String(localized: "wartet", bundle: .main)
        case .resultSubmitted: String(localized: "Ergebnis liegt vor", bundle: .main)
        case .integrated, .verified: String(localized: "übernommen", bundle: .main)
        case .failed, .cancelled: String(localized: "abgebrochen", bundle: .main)
        case .unknown: String(localized: "unbekannt", bundle: .main)
        }
    }

    func leitstandTask(_ command: LeitstandTaskCommand) async -> LeitstandCommandResult {
        // Only a task the dashboard lists: an accepted one's acceptance is not written again from there.
        guard let orchestration, let id = UUID(uuidString: command.taskID).map(OrchestrationTaskID.init(rawValue:)),
              let row = leitstandListedTasks().first(where: { $0.id == id }) else { return Self.leitstandGone }
        switch command.kind {
        case .verifyReview: return await leitstandVerifyReview(command, of: row, controller: orchestration)
        case .refresh: return await leitstandRefresh(row)
        case .assess, .evidence, .accept, .review: break
        }
        // A form written for an older contract is refused before anything is read from it.
        guard let contract = command.fields["contract"], contract == row.contractRevision else {
            return .rejected("target_gone", String(
                localized: "Der Vertrag der Aufgabe hat sich geändert. Lade die Aufgabe neu.", bundle: .main,
            ))
        }
        if command.kind == .review {
            return await leitstandReview(command, of: row, controller: orchestration)
        }
        guard let saved = await leitstandRecord(command, contract: contract, taskID: id, controller: orchestration)
        else { return Self.leitstandMalformed }
        return saved ? .done : .rejected("not_permitted", orchestration.notice ?? String(
            localized: "Das wurde nicht gespeichert.", bundle: .main,
        ))
    }

    /// Nil when a field does not name a known value or breaks the forms' bounds.
    private func leitstandRecord(
        _ command: LeitstandTaskCommand, contract: String, taskID: OrchestrationTaskID,
        controller: OrchestrationController,
    ) async -> Bool? {
        let fields = command.fields
        guard let candidate = fields["candidate"], candidate.count <= 240,
              (fields["environment"] ?? "").count <= 500 else { return nil }
        switch command.kind {
        case .accept:
            guard let acceptedBy = fields["acceptedBy"], let note = fields["note"] else { return nil }
            return await controller.recordWorkflowAcceptance(
                taskID: taskID, expectedContractRevision: contract, acceptedBy: acceptedBy, candidate: candidate,
                note: note,
            )
        case .assess:
            guard let status = fields["status"].flatMap(WorkflowCriterionStatus.init(rawValue:)),
                  let criterion = fields["criterionID"], let environment = fields["environment"],
                  let evidence = fields["evidence"], let summary = fields["summary"] else { return nil }
            return await controller.recordWorkflowAssessment(
                WorkflowCriterionAssessment(
                    criterionID: criterion, status: status, contractRevision: contract, candidate: candidate,
                    environment: environment, evidenceReference: evidence, summary: summary, recordedAt: Date(),
                ), taskID: taskID, expectedContractRevision: contract,
            )
        case .evidence:
            guard let stage = fields["stage"].flatMap(WorkflowStage.init(rawValue:)),
                  let method = fields["method"].flatMap(WorkflowEvidenceAttestation.Method.init(rawValue:)),
                  let reference = fields["reference"] else { return nil }
            return await controller.recordWorkflowEvidence(
                WorkflowStageEvidence(
                    stage: stage, reference: reference, revision: contract, candidate: candidate,
                    environment: fields["environment"], summary: fields["summary"],
                    attestation: .init(
                        method: method, independent: command.independent, reference: fields["attestation"],
                    ),
                ), taskID: taskID, expectedContractRevision: contract,
            )
        case .review, .verifyReview, .refresh:
            return nil
        }
    }

    /// "Prüfung übernehmen": a returned review of this task becomes its evidence. The controller checks
    /// state, revision, contract and independence of the package.
    private func leitstandVerifyReview(
        _ command: LeitstandTaskCommand, of row: WorkflowTaskProjection, controller: OrchestrationController,
    ) async -> LeitstandCommandResult {
        guard let revision = command.revision, let packageID = command.fields["packageID"].flatMap(UUID.init),
              let package = row.packages.first(where: { $0.id.rawValue == packageID && $0.kind == .review })
        else { return Self.leitstandGone }
        let saved = await controller.verifyReviewPackage(package.id, expectedRevision: revision)
        return saved ? .done : .rejected("not_permitted", controller.notice ?? String(
            localized: "Das wurde nicht gespeichert.", bundle: .main,
        ))
    }

    /// Reads the task's own contract document again; the path is the Mac's, the browser names none.
    private func leitstandRefresh(_ row: WorkflowTaskProjection) async -> LeitstandCommandResult {
        guard let path = row.documentPath else { return Self.leitstandGone }
        let notice = await readWorkflowDocument(at: URL(fileURLWithPath: path), expectedPath: path)
        return notice.map { .rejected("not_permitted", $0) } ?? .done
    }

    /// A review order for another connected session, created and sent as the Mac's form did.
    private func leitstandReview(
        _ command: LeitstandTaskCommand, of row: WorkflowTaskProjection, controller: OrchestrationController,
    ) async -> LeitstandCommandResult {
        let fields = command.fields
        guard let stage = fields["stage"].flatMap(WorkflowStage.init(rawValue:)),
              let candidate = fields["candidate"] else { return Self.leitstandMalformed }
        guard let session = workspaceSessions
            .first(where: { Self.leitstandID($0.id) == fields["reviewerSessionID"]?.lowercased() }),
            let reviewer = controller.currentContext(forSession: session.id)?.identity,
            reviewer != row.task.workflowOwner else {
            return .rejected("target_gone", String(
                localized: "Die prüfende Session ist nicht mehr verbunden oder baut selbst an der Aufgabe.",
                bundle: .main,
            ))
        }
        guard let package = await controller.createReviewPackage(
            parentTaskID: row.id, reviewer: reviewer, stage: stage, candidate: candidate, files: command.files,
            criteria: command.criteria,
        ) else {
            return .rejected("not_permitted", controller.notice ?? String(
                localized: "Das wurde nicht gespeichert.", bundle: .main,
            ))
        }
        // The order exists from here on; whether it also went out is what the dispatch says.
        let sent = await dispatchWorkPackage(package.id, revision: package.revision)
        return LeitstandCommandResult(
            state: .done, message: String(localized: "Prüfauftrag angelegt.", bundle: .main) + " " + sent,
        )
    }
}
