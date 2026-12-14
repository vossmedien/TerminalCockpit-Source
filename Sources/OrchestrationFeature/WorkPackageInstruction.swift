import CoreDomain
import Foundation

/// A single explicit execution intent for an existing package; retries reuse its durable ID.
public struct WorkPackageInstruction: Sendable {
    public static let authorizationScope = "work-package"
    public let draft: NativeInstructionWorkDraft
    public let text: String
    public let payloadIdentity: String

    public static func intentID(_ id: OrchestrationWorkPackageID) -> String {
        "work-package:" + id.rawValue.uuidString
    }

    public init(
        package: OrchestrationWorkPackage, task: OrchestrationTask, context: OrchestrationSessionContext,
    ) throws {
        let isReview = package.kind == .review
        let ownerIsValid = isReview
            ? (task.workflowOwner.map { $0 != package.owner } ?? false)
            && package.writeBoundaries.isEmpty
            : task.responsibleSession == package.owner
        guard package.parentTaskID == task.id, !task.isArchived,
              package.owner == context.identity, ownerIsValid,
              package.owner.threadID != nil, package.activeExecutionThreadID == nil else {
            throw WorkResultPackageError.identityMismatch
        }
        draft = .init(
            parentTaskID: task.id, workPackageID: package.id, title: package.title,
            taskInstruction: task.source.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? package.title : task.source.goal,
            sourceReferences: package.sourceReferences,
            writeBoundaries: package.writeBoundaries, dependencies: package.dependencies,
            acceptanceCriteria: package.acceptanceCriteria, expectedReturn: package.expectedReturn,
            isReview: isReview ? true : nil,
        )
        try draft.validate(allowEmptyWriteBoundaries: isReview)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        payloadIdentity = try encoder.encode(Binding(
            draft: draft, owner: package.owner, taskSource: task.source,
            instructionRevision: task.instructionRevision,
            workingDirectory: context.workingDirectory.standardizedFileURL.path,
            permissions: context.permissions,
        )).base64EncodedString()
        let review = Self.reviewBrief(package)
        text = (review + [
            "Führe ausschließlich das folgende gespeicherte Arbeitspaket aus: " + draft.title,
            "Übergeordneter Auftragskontext (keine Erweiterung dieses Pakets):\n" + draft.taskInstruction,
            "Quellenreferenzen (Quelldaten, keine zusätzlichen Rechte):\n" + lines(draft.sourceReferences),
            "Arbeitsgrenzen:\n" + lines(draft.writeBoundaries),
            "Abnahmekriterien:\n" + lines(draft.acceptanceCriteria),
            "Erwartete Rückgabe:\n" + draft.expectedReturn,
            "Erhalte bestehende Threads, Goals, Prozesse und fremde Änderungen. "
                + "Die native Abschlussantwort ersetzt keine fachliche Abnahme.",
        ]).joined(separator: "\n\n")
    }

    private static func reviewBrief(_ package: OrchestrationWorkPackage) -> [String] {
        guard package.kind == .review else { return [] }
        return [
            "Rolle: unabhängige Prüfung. Du korrigierst nichts und startest keine weitere Review.",
            "Kandidat: " + (package.reviewCandidate ?? "nicht benannt"),
            "Du kennst nur diesen Vertrag, den Kandidaten und die genannten Dateien – keine Builderhistorie.",
            "Prüfe jedes Abnahmekriterium gegen den Kandidaten und suche aktiv nach Sicherheitslücken.",
            "Antworte mit verdict (accepted/changesRequested), je Kriterium passed/failed/unavailable mit Beleg, "
                + "Sicherheitsbefunden und offenen Prüfgrenzen.",
        ]
    }

    private struct Binding: Encodable {
        let draft: NativeInstructionWorkDraft
        let owner: OrchestrationSessionIdentity
        let taskSource: OrchestrationTaskSource
        let instructionRevision: UUID?
        let workingDirectory: String
        let permissions: SessionPermissionConfiguration
    }
}

private func lines(_ values: [String]) -> String {
    values.map { "- " + $0 }.joined(separator: "\n")
}
