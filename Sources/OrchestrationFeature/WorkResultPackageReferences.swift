import CoreDomain
import Foundation

/// Refreshes explicitly stored package references while preserving the original native answer provenance.
enum WorkResultPackageReferences {
    static func matchesCurrentContract(_ result: WorkResultPackage, package: OrchestrationWorkPackage) -> Bool {
        guard let digest = result.source.semanticContractDigest,
              let current = try? WorkResultPackageProjection.semanticContractDigest(package) else { return false }
        return digest == current
    }

    /// A repeated observation never invents a missing legacy binding or retargets the original answer.
    static func preservingOriginalSource(
        _ result: WorkResultPackage, previous: WorkResultPackage?,
    ) throws -> WorkResultPackage {
        guard let previous, previous.source.receiptID == result.source.receiptID,
              previous.source.intentID == result.source.intentID, previous.source.target == result.source.target,
              previous.source.threadID == result.source.threadID, previous.source.turnID == result.source.turnID
        else { return result }
        return try .init(
            source: previous.source, nativeStatus: result.nativeStatus, answerCoverage: result.answerCoverage,
            answerExcerpt: result.answerExcerpt, answerIsClipped: result.answerIsClipped,
            sourceReferences: result.sourceReferences, artifacts: result.artifacts,
            referencesAreClipped: result.referencesAreClipped,
        )
    }

    static func refresh(_ result: WorkResultPackage, package: OrchestrationWorkPackage) throws -> WorkResultPackage {
        // An account handoff may change the current owner. It must never retarget the historical answer.
        guard result.source.workPackageID == package.id else { throw WorkResultPackageError.identityMismatch }
        let references = Array(package.sourceReferences.prefix(WorkResultPackage.maximumReferences))
        let artifacts = package.evidence.prefix(WorkResultPackage.maximumReferences).map {
            WorkResultArtifact(
                reference: $0.reference,
                summary: $0.summary,
                recordedAt: $0.recordedAt,
                kind: kind($0.reference),
            )
        }
        return try .init(
            source: result.source, nativeStatus: result.nativeStatus, answerCoverage: result.answerCoverage,
            answerExcerpt: result.answerExcerpt, answerIsClipped: result.answerIsClipped,
            sourceReferences: references, artifacts: artifacts,
            referencesAreClipped: package.sourceReferences.count > references.count || package.evidence
                .count > artifacts.count,
        )
    }

    private static func kind(_ reference: String) -> WorkResultArtifact.Kind {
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
