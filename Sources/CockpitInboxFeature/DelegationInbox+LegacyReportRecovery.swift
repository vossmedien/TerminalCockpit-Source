import CoreDomain
import CryptoKit
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Pins an operator observation to one original launch and immutable native history.
public struct LegacyReportRecoveryExpectation: Codable, Equatable, Sendable {
    public let launchReceiptID: UUID
    public let launchRevision: Int
    public let delegationDigest: String
    public let transcriptPath: String
    public let transcriptDigest: String
    public let callRecordID: UUID
    public let resultRecordID: UUID
    public let goalRecordID: UUID
    public let toolUseID: String

    public init(
        launchReceiptID: UUID, launchRevision: Int, delegationDigest: String, transcriptPath: String,
        transcriptDigest: String, recordIDs: (call: UUID, result: UUID, goal: UUID), toolUseID: String,
    ) {
        self.launchReceiptID = launchReceiptID; self.launchRevision = launchRevision
        self.delegationDigest = delegationDigest; self.transcriptPath = transcriptPath
        self.transcriptDigest = transcriptDigest; callRecordID = recordIDs.call
        resultRecordID = recordIDs.result; goalRecordID = recordIDs.goal; self.toolUseID = toolUseID
    }

    public func validate() throws {
        guard launchRevision >= 0, Self.isDigest(delegationDigest), Self.isDigest(transcriptDigest),
              transcriptPath.hasPrefix("/"), transcriptPath.hasSuffix(".jsonl"), transcriptPath.utf8.count <= 4096,
              !transcriptPath.contains(where: { $0.isNewline || $0 == "\0" }),
              Set([callRecordID, resultRecordID, goalRecordID]).count == 3,
              !toolUseID.isEmpty, toolUseID.utf8.count <= 256,
              !toolUseID.contains(where: { $0.isWhitespace || $0 == "\0" })
        else { throw DelegationLaunchReconciliationError.invalid("legacy_report") }
    }

    public static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }
}

/// Values from the accepted native tool call, never a new DelegationReport or intake timestamp.
public struct LegacyReportRecoveryContent: Codable, Equatable, Sendable {
    public let outcome: DelegationOutcome
    public let summary: String
    public let path: String
    public let nextStep: String
    public let acknowledgedAt: String
    public let recordDigests: [String]

    public init(
        outcome: DelegationOutcome, summary: String, path: String, nextStep: String,
        acknowledgedAt: String, recordDigests: [String],
    ) {
        self.outcome = outcome; self.summary = summary; self.path = path; self.nextStep = nextStep
        self.acknowledgedAt = acknowledgedAt; self.recordDigests = recordDigests
    }

    public func report() throws -> ExternalDelegationReceipt.Report {
        let fractional = ISO8601DateFormatter(); fractional.formatOptions.insert(.withFractionalSeconds)
        guard let date = fractional.date(from: acknowledgedAt) ?? ISO8601DateFormatter().date(from: acknowledgedAt),
              recordDigests.count == 3, recordDigests.allSatisfy(LegacyReportRecoveryExpectation.isDigest),
              [summary, path, nextStep].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw DelegationLaunchReconciliationError.invalid("legacy_report_content") }
        return .init(
            outcome: outcome.rawValue, summary: ExternalDelegationReceipt.redactedSummary(summary), path: path,
            nextStep: ExternalDelegationReceipt.redactedSummary(nextStep),
            reportedAt: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)),
        )
    }
}

/// Kept inside the existing receipt, atomically with the original report and its reported state.
public struct LegacyReportRecoveryProvenance: Codable, Equatable, Sendable {
    public let requestID: String
    public let requestDigest: String
    public let operatorCaller: OrchestratorMessageCaller
    public let expectation: LegacyReportRecoveryExpectation
    public let launchDigest: String
    public let contentDigest: String
    public let recordDigests: [String]
    public let acknowledgedAt: String
    public let recoveredAt: Date

    public static func digest(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try bytesDigest(encoder.encode(value))
    }

    public static func bytesDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public extension DelegationInbox {
    /// Same-user policy boundary, shared with cockpit_report. The caller supplies fresh synchronous
    /// MainActor guards under this lock; it must not await between their check and this small save.
    func recoverLegacyReport(
        _ request: DelegationLaunchReconciliationRequest, launch: NativeInstructionReceipt,
        content: LegacyReportRecoveryContent, now: Date = Date(), authorize: () throws -> Void,
    ) throws -> LegacyReportRecoveryProvenance {
        try withReportWriterLock {
            try authorize()
            guard request.isLegacyReportRecovery, let expected = request.legacyReport,
                  launch.receiptID == expected.launchReceiptID, launch.revision == expected.launchRevision,
                  launch.intentID == request.intentID else { throw DelegationLaunchReconciliationError.conflict }
            let (original, bytes) = try legacyReportReceipt(id: request.originalDelegationID)
            let report = try content.report()
            let requestDigest = try LegacyReportRecoveryProvenance.digest(request)
            let launchDigest = try LegacyReportRecoveryProvenance.digest(launch)
            let contentDigest = try LegacyReportRecoveryProvenance.digest(content)
            if let prior = try matchingLegacyReport(original, request: request, launch: launch, content: content) {
                return prior
            }
            guard original.mayStillReport,
                  LegacyReportRecoveryProvenance.bytesDigest(bytes) == expected.delegationDigest
            else { throw DelegationLaunchReconciliationError.conflict }
            try requireNoLegacyWorkFile(request.originalDelegationID)
            let time = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
            let proof = LegacyReportRecoveryProvenance(
                requestID: request.id, requestDigest: requestDigest, operatorCaller: request.caller,
                expectation: expected, launchDigest: launchDigest, contentDigest: contentDigest,
                recordDigests: content.recordDigests, acknowledgedAt: content.acknowledgedAt, recoveredAt: time,
            )
            var recovered = original
            recovered.report = report; recovered.legacyReportRecovery = proof
            recovered.state = .reported; recovered.updatedAt = time
            try save(recovered)
            guard externalReceipt(id: original.id) == recovered else {
                throw DelegationLaunchReconciliationError.conflict
            }
            return proof
        }
    }

    /// Reads an already committed effect. Finishing its observation does not authorize another import.
    func recoveredLegacyReport(
        _ request: DelegationLaunchReconciliationRequest, launch: NativeInstructionReceipt,
        content: LegacyReportRecoveryContent,
    ) throws -> LegacyReportRecoveryProvenance? {
        let (original, _) = try legacyReportReceipt(id: request.originalDelegationID)
        return try matchingLegacyReport(original, request: request, launch: launch, content: content)
    }

    private func matchingLegacyReport(
        _ original: ExternalDelegationReceipt, request: DelegationLaunchReconciliationRequest,
        launch: NativeInstructionReceipt, content: LegacyReportRecoveryContent,
    ) throws -> LegacyReportRecoveryProvenance? {
        guard let prior = original.legacyReportRecovery else { return nil }
        guard request.isLegacyReportRecovery, original.state == .reported,
              try original.report == content.report(), prior.requestID == request.id,
              prior.operatorCaller == request.caller, prior.expectation == request.legacyReport,
              prior.recordDigests == content.recordDigests, prior.acknowledgedAt == content.acknowledgedAt,
              try prior.requestDigest == LegacyReportRecoveryProvenance.digest(request),
              try prior.launchDigest == LegacyReportRecoveryProvenance.digest(launch),
              try prior.contentDigest == LegacyReportRecoveryProvenance.digest(content) else {
            throw DelegationLaunchReconciliationError.conflict
        }
        return prior
    }

    /// A malformed or indirect receipt is unknown. No legacy recovery reads through a symlink.
    func legacyReportReceipt(id: String) throws -> (ExternalDelegationReceipt, Data) {
        guard ExternalDelegationReceipt.isValidID(id) else { throw DelegationLaunchReconciliationError.conflict }
        let url = directory.appending(path: ExternalDelegationReceipt.fileName(id))
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DelegationLaunchReconciliationError.sourceUnavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 131_072,
              let data = try handle.read(upToCount: 131_073), data.count == Int(info.st_size) else {
            throw DelegationLaunchReconciliationError.sourceUnavailable
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(ExternalDelegationReceipt.self, from: data)
        guard receipt.id == id else { throw DelegationLaunchReconciliationError.conflict }
        return (receipt, data)
    }

    private func requireNoLegacyWorkFile(_ id: String) throws {
        // Throw on listing failure and hold even a malformed pending file; absence must be proven.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let requests = ["request-", Self.planningPrefix, Self.replanningPrefix].map { $0 + id + ".json" }
        guard !names.contains(where: { requests.contains($0)
                || ($0.hasPrefix("report-" + id + "-") && $0.hasSuffix(".json"))
        }) else {
            throw DelegationLaunchReconciliationError.conflict
        }
    }
}
