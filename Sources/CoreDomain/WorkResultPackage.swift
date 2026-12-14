import Foundation

public enum WorkResultNativeStatus: String, Codable, Sendable {
    case inProgress, completed, interrupted, failed, unknown
}

public enum WorkResultAnswerCoverage: String, Codable, Sendable {
    case explicitFinal, legacyUnphased, none, missing, searchLimited
}

public struct WorkResultSource: Codable, Equatable, Sendable {
    public let workPackageID: OrchestrationWorkPackageID
    public let workPackageRevision: Int
    public let receiptID: UUID
    public let intentID: String
    public let target: NativeInstructionTarget
    public let threadID: String
    public let turnID: String
    public let observedAt: Date
    /// Immutable binding to the executed contract, not an owner or verification credential.
    /// Missing legacy binding stays unknown; never infer it from the current package.
    /// The domain-separated canonical v1 encoding is defined by WorkResultPackageProjection.
    public let semanticContractDigest: String?
    public init(
        workPackageID: OrchestrationWorkPackageID, workPackageRevision: Int,
        receiptID: UUID, intentID: String, target: NativeInstructionTarget,
        threadID: String, turnID: String, observedAt: Date, semanticContractDigest: String? = nil,
    ) {
        self.workPackageID = workPackageID
        self.workPackageRevision = workPackageRevision
        self.receiptID = receiptID
        self.intentID = intentID
        self.target = target
        self.threadID = threadID
        self.turnID = turnID
        self.observedAt = observedAt
        self.semanticContractDigest = semanticContractDigest
    }

    public func validate() throws {
        guard workPackageRevision >= 0, valid(intentID, maximum: 1024),
              valid(threadID, maximum: 1024), valid(turnID, maximum: 1024),
              target.threadID == nil || target.threadID == threadID,
              observedAt.timeIntervalSince1970.isFinite,
              semanticContractDigest.map({ digest in
                  digest.utf8.count == 64 && digest.utf8.allSatisfy {
                      (48 ... 57).contains($0) || (65 ... 70).contains($0) || (97 ... 102).contains($0)
                  }
              }) ?? true else {
            throw WorkResultPackageError.invalidPackage
        }
    }

    private func valid(_ value: String, maximum: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.utf8.count <= maximum && !value.utf8.contains(0)
    }
}

/// Bounded presentation of a specific native result and existing work-package evidence.
/// Native completion is not acceptance of the work; this type carries no verified flag.
public struct WorkResultPackage: Codable, Equatable, Identifiable, Sendable {
    public static let maximumAnswerCharacters = 6000
    public static let maximumReferences = 32
    public var id: UUID {
        source.receiptID
    }

    public let source: WorkResultSource
    public let nativeStatus: WorkResultNativeStatus
    public let answerCoverage: WorkResultAnswerCoverage
    public let answerExcerpt: String?
    public let answerIsClipped: Bool
    public let sourceReferences: [String]
    public let artifacts: [WorkResultArtifact]
    public let referencesAreClipped: Bool

    public init(
        source: WorkResultSource, nativeStatus: WorkResultNativeStatus, answerCoverage: WorkResultAnswerCoverage,
        answerExcerpt: String?, answerIsClipped: Bool,
        sourceReferences: [String], artifacts: [WorkResultArtifact], referencesAreClipped: Bool,
    ) throws {
        self.source = source
        self.nativeStatus = nativeStatus
        self.answerCoverage = answerCoverage
        self.answerExcerpt = answerExcerpt
        self.answerIsClipped = answerIsClipped
        self.sourceReferences = sourceReferences
        self.artifacts = artifacts
        self.referencesAreClipped = referencesAreClipped
        try validate()
    }

    public func validate() throws {
        try source.validate()
        let hasAnswer = [.explicitFinal, .legacyUnphased].contains(answerCoverage)
        guard hasAnswer == (answerExcerpt != nil), hasAnswer || !answerIsClipped,
              answerExcerpt.map({ $0.count <= Self.maximumAnswerCharacters
                      && $0.utf8.count <= Self.maximumAnswerCharacters * 4 && !$0.utf8.contains(0) }) ?? true,
              sourceReferences.count <= Self.maximumReferences,
              sourceReferences.allSatisfy({ valid($0, maximum: 4096) }),
              artifacts.count <= Self.maximumReferences else {
            throw WorkResultPackageError.invalidPackage
        }
        try artifacts.forEach { try $0.validate() }
    }

    private func valid(_ value: String, maximum: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.utf8.count <= maximum && !value.utf8.contains(0)
    }
}

public enum WorkResultPackageError: Error, Equatable, Sendable {
    case identityMismatch, invalidPackage, invalidArtifact
}
