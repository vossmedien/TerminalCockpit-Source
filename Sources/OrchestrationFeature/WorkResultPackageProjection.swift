import CodexAPI
import CoreDomain
import CryptoKit
import Foundation

/// Maps supplied native evidence only. No native read, evaluation, file access or state transition.
public enum WorkResultPackageProjection {
    public static func project(
        package: OrchestrationWorkPackage, record: NativeInstructionRecord, result: CodexNativeTurnResult,
    ) throws -> WorkResultPackage {
        try validateIdentity(package: package, record: record, result: result)
        let receipt = record.receipt
        let excerpt = result.lookup == .found ? result.answer.map(boundedAnswer) : nil
        let references = Array(package.sourceReferences.prefix(WorkResultPackage.maximumReferences))
        let evidence = package.evidence.prefix(WorkResultPackage.maximumReferences)
        let artifacts = evidence.map {
            WorkResultArtifact(
                reference: $0.reference, summary: $0.summary, recordedAt: $0.recordedAt,
                kind: kind(of: $0.reference),
            )
        }
        return try .init(
            source: .init(
                workPackageID: package.id, workPackageRevision: package.revision,
                receiptID: receipt.receiptID, intentID: receipt.intentID, target: receipt.target,
                threadID: result.threadID, turnID: result.turnID, observedAt: result.observedAt,
                semanticContractDigest: semanticContractDigest(package),
            ),
            nativeStatus: result.lookup == .found
                ? WorkResultNativeStatus(rawValue: result.status.rawValue) ?? .unknown : .unknown,
            answerCoverage: coverage(result),
            answerExcerpt: excerpt,
            answerIsClipped: result.lookup == .found && (result.answerClipped || excerpt != result.answer),
            sourceReferences: references, artifacts: artifacts,
            referencesAreClipped: package.sourceReferences.count > references.count || package.evidence
                .count > artifacts.count,
        )
    }

    /// Preserve whole Characters while satisfying both limits of the result-package contract.
    private static func boundedAnswer(_ answer: String) -> String {
        let maximumBytes = WorkResultPackage.maximumAnswerCharacters * 4
        let prefix = answer.prefix(WorkResultPackage.maximumAnswerCharacters)
        guard prefix.utf8.count > maximumBytes else { return String(prefix) }
        var excerpt = ""
        var byteCount = 0
        for character in prefix {
            let characterBytes = String(character).utf8.count
            guard characterBytes <= maximumBytes - byteCount else { break }
            excerpt.append(character)
            byteCount += characterBytes
        }
        return excerpt
    }

    private static func validateIdentity(
        package: OrchestrationWorkPackage, record: NativeInstructionRecord, result: CodexNativeTurnResult,
    ) throws {
        let owner = package.owner
        let receipt = record.receipt
        guard let draft = record.workDraft, matchesContract(package, draft: draft),
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase),
              supportedEngines.contains(receipt.target.engineIdentifier),
              receipt.target.projectID == owner.projectID, receipt.target.accountID == owner.accountID,
              receipt.target.sessionID == owner.sessionID,
              owner.threadID == result.threadID,
              (receipt.observedThreadID ?? receipt.target.threadID) == result.threadID,
              receipt.nativeTurnID == result.turnID,
              !(receipt.baselineTurnIDs ?? []).contains(result.turnID),
              result.observedAt >= receipt.queuedAt else {
            throw WorkResultPackageError.identityMismatch
        }
    }

    /// Engines whose AppShell reader returns this exact turn's own native output.
    static let supportedEngines: Set<String> = ["codex", "claude"]

    static func matchesContract(_ package: OrchestrationWorkPackage, draft: NativeInstructionWorkDraft) -> Bool {
        package.id == draft.workPackageID && package.parentTaskID == draft.parentTaskID
            && package.title == draft.title && package.sourceReferences == draft.sourceReferences
            && package.writeBoundaries == draft.writeBoundaries && package.dependencies == draft.dependencies
            && package.acceptanceCriteria == draft.acceptanceCriteria && package.expectedReturn == draft.expectedReturn
    }

    /// v1: SHA256(namespace UTF8 + one NUL byte + compact UTF8 JSON), lowercase hex.
    /// Namespace: TerminalCockpit.work-package-contract/v1. No BOM, insignificant whitespace or escaped slashes.
    /// Fixed sorted key order: acceptanceCriteria, dependencies, expectedReturn, id, parentTaskID,
    /// sourceReferences, title, version, writeBoundaries; UUID wrappers contain only rawValue.
    /// Arrays preserve stored order; strings have standard JSON escaping without Unicode normalization.
    /// Title/return identify work/output, criteria define acceptance, sources bind inputs,
    /// boundaries constrain writes, dependencies bind prerequisites; IDs bind the task/package.
    /// Status, evidence, owner, timestamps and revision are excluded. Identity guards remain required.
    static func semanticContractDigest(_ package: OrchestrationWorkPackage) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data("TerminalCockpit.work-package-contract/v1\u{0}".utf8)
        try data.append(encoder.encode(SemanticContract(package)))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct SemanticContract: Encodable {
        let version = 1
        let id: OrchestrationWorkPackageID
        let parentTaskID: OrchestrationTaskID
        let title: String
        let sourceReferences: [String]
        let writeBoundaries: [String]
        let dependencies: [OrchestrationWorkPackageID]
        let acceptanceCriteria: [String]
        let expectedReturn: String

        init(_ package: OrchestrationWorkPackage) {
            id = package.id
            parentTaskID = package.parentTaskID
            title = package.title
            sourceReferences = package.sourceReferences
            writeBoundaries = package.writeBoundaries
            dependencies = package.dependencies
            acceptanceCriteria = package.acceptanceCriteria
            expectedReturn = package.expectedReturn
        }
    }

    private static func coverage(_ result: CodexNativeTurnResult) -> WorkResultAnswerCoverage {
        switch result.lookup {
        case .missing: .missing
        case .searchLimited: .searchLimited
        case .found: WorkResultAnswerCoverage(rawValue: result.answerCoverage.rawValue) ?? .none
        }
    }

    private static func kind(of reference: String) -> WorkResultArtifact.Kind {
        if reference.hasPrefix("/") {
            return .localFile
        }
        if let url = URLComponents(string: reference),
           ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
           url.host?.isEmpty == false, url.user == nil, url.password == nil {
            return .webURL
        }
        return .reference
    }
}
