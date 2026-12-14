import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Plans one read-only review package for a session other than the builder.
    @discardableResult
    func createReviewPackage(
        parentTaskID: OrchestrationTaskID, reviewer: OrchestrationSessionIdentity,
        stage: WorkflowStage, candidate: String, files: [String], criteria: [String],
    ) async -> OrchestrationWorkPackage? {
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedFiles = files.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.utf8.count <= 1000 }
        let files = Array(requestedFiles.prefix(10))
        let criteria = normalized(criteria, limit: 12, maximumLength: 1000)
        guard let parent = state.tasks.first(where: { $0.id == parentTaskID && !$0.isArchived }),
              let builder = parent.workflowOwner, builder != reviewer,
              let row = WorkflowTaskProjection.make(state: state).first(where: { $0.id == parentTaskID }),
              stage == .codeReview || stage == .security, requestedFiles.count <= 10,
              state.settings.selectedSessions.contains(reviewer), reviewer.threadID != nil,
              !candidate.isEmpty, candidate.utf8.count <= 240, !criteria.isEmpty else {
            notice = "Prüfauftrag nicht angelegt: unabhängige Session, Kandidat, höchstens 10 Dateien "
                + "und Kriterien sind erforderlich."
            return nil
        }
        let package = OrchestrationWorkPackage(
            parentTaskID: parentTaskID, owner: reviewer,
            title: (stage == .security ? "Sicherheitsprüfung" : "Unabhängiger Review")
                + ": " + String(parent.source.goal.prefix(80)),
            sourceReferences: ["review-candidate:" + candidate, "review-stage:" + stage.rawValue]
                + files.map { "file:" + $0 },
            writeBoundaries: [], acceptanceCriteria: criteria,
            expectedReturn: "Verdict accepted oder changesRequested; je Kriterium passed/failed/unavailable "
                + "mit Beleg; Sicherheitsbefunde; offene Prüfgrenzen. Keine Korrekturen, keine weitere Review.",
            status: .planned, kind: .review, reviewStage: stage, reviewCandidate: candidate,
            reviewContractRevision: row.contractRevision,
        )
        let original = state
        state.workPackages.append(package)
        do {
            _ = try state.bounded()
            try await persist()
            notice = nil
            return package
        } catch {
            state = original
            fail(error)
            return nil
        }
    }

    /// Accepts a finished review package and binds its evidence to the current parent contract.
    @discardableResult
    func verifyReviewPackage(
        _ id: OrchestrationWorkPackageID, expectedRevision: Int, summary: String = "",
    ) async -> Bool {
        guard let packageIndex = state.workPackages.firstIndex(where: { $0.id == id }),
              let parentIndex = state.tasks.firstIndex(where: {
                  $0.id == state.workPackages[packageIndex].parentTaskID && !$0.isArchived
              }),
              let row = WorkflowTaskProjection.make(state: state).first(where: {
                  $0.id == state.tasks[parentIndex].id
              })
        else {
            notice = "Prüfung nicht übernommen: Auftrag nicht mehr vorhanden."
            return false
        }
        let package = state.workPackages[packageIndex]
        guard package.kind == .review, let stage = package.reviewStage,
              package.status == .resultSubmitted, package.revision == expectedRevision,
              package.reviewContractRevision == row.contractRevision,
              package.owner != state.tasks[parentIndex].workflowOwner
        else {
            notice = "Prüfung nicht übernommen: Paket, Vertragsrevision oder Unabhängigkeit passen nicht."
            return false
        }
        return await attachReview(
            package: package, packageIndex: packageIndex, parentIndex: parentIndex,
            stage: stage, contractRevision: row.contractRevision, summary: summary,
        )
    }

    private func attachReview(
        package: OrchestrationWorkPackage, packageIndex: Int, parentIndex: Int,
        stage: WorkflowStage, contractRevision: String, summary: String,
    ) async -> Bool {
        let note = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = package.resultPackage?.answerExcerpt ?? "Unabhängige Prüfung abgeschlossen."
        let evidence = WorkflowStageEvidence(
            stage: stage, reference: "review-package:" + package.id.rawValue.uuidString,
            revision: contractRevision, candidate: package.reviewCandidate,
            environment: "unabhängige Session " + package.owner.sessionID.rawValue.uuidString,
            summary: String((note.isEmpty ? fallback : note).prefix(2000)),
            attestation: .init(
                method: .independentSession, independent: true,
                reference: package.owner.sessionID.rawValue.uuidString,
            ),
        )
        let original = state
        var metadata = state.tasks[parentIndex].workflow ?? .init()
        metadata.evidence.removeAll { $0.stage == stage && $0.revision == contractRevision }
        metadata.evidence.append(evidence)
        do { try metadata.validate() } catch { fail(error); return false }
        state.tasks[parentIndex].workflow = metadata
        state.workPackages[packageIndex].status = .verified
        state.workPackages[packageIndex].statusReason = "Unabhängige Prüfung übernommen; Nachweis am Vertrag gebunden."
        state.workPackages[packageIndex].revision += 1
        state.workPackages[packageIndex].updatedAt = Date()
        do {
            try await persist()
            notice = nil
            return true
        } catch {
            state = original
            fail(error)
            return false
        }
    }

    private func normalized(_ values: [String], limit: Int, maximumLength: Int) -> [String] {
        Array(
            values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.utf8.count <= maximumLength }
                .prefix(limit),
        )
    }
}
