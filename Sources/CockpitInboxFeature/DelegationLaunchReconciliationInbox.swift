import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Uses the existing delegation directory. Original launch receipts and payloads are never replaced.
public struct DelegationLaunchReconciliationInbox: Sendable {
    let inbox: DelegationInbox
    private static let prefix = "delegation-launch-reconcile-"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: DelegationLaunchReconciliationRequest) throws
        -> DelegationLaunchReconciliationReceipt {
        _ = try DelegationLaunchReconciliationRequest(
            id: request.id, originalDelegationID: request.originalDelegationID, caller: request.caller,
            externalAgentID: request.externalAgentID,
            purpose: request.purpose, legacyReport: request.legacyReport,
        )
        return try locked {
            if let receipt = try read(request.id) {
                guard receipt.request.hasSameIntent(as: request) else {
                    throw DelegationLaunchReconciliationError.conflict
                }
                return receipt
            }
            // Restore-claim markers and unresolved observations stay live; see InboxReceiptRetention.
            guard try InboxReceiptRetention.admit(
                receipts().map {
                    .init(
                        id: $0.request.id,
                        finished: [.bound, .refused, .reportRecovered].contains($0.phase)
                            && $0.originalRestoreClaim == nil,
                        updatedAt: $0.updatedAt,
                    )
                },
                directory: inbox.directory, prefix: Self.prefix,
            ) else {
                throw DelegationLaunchReconciliationError.invalid("receipt_capacity")
            }
            return try write(.init(request: request, phase: .queued, updatedAt: Date()))
        }
    }

    public func status(id: String, caller: OrchestratorMessageCaller, externalAgentID: String? = nil) throws
        -> DelegationLaunchReconciliationReceipt {
        guard let receipt = try read(Self.key(id)), receipt.request.sameOriginalCaller(caller),
              receipt.request.externalAgentID == externalAgentID else {
            throw DelegationLaunchReconciliationError.notFound
        }
        return receipt
    }

    public func receipts() throws -> [DelegationLaunchReconciliationReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            return try read(Self.key(String(name.dropFirst(Self.prefix.count).dropLast(5))))
        }.sorted { $0.request.createdAt < $1.request.createdAt }
    }

    /// The existing consumer owns the single observation; a second consumer cannot claim it.
    public func claim(_ request: DelegationLaunchReconciliationRequest) throws
        -> DelegationLaunchReconciliationReceipt {
        try locked {
            guard var receipt = try read(request.id), receipt.request.hasSameIntent(as: request),
                  receipt.phase == .queued else { throw DelegationLaunchReconciliationError.conflict }
            receipt.phase = .checking; receipt.updatedAt = Date()
            return try write(receipt)
        }
    }

    public func finish(_ result: DelegationLaunchReconciliationReceipt) throws
        -> DelegationLaunchReconciliationReceipt {
        guard [.bound, .unresolved, .refused, .reportRecovered].contains(result.phase),
              result.detail.map({ $0.utf8.count <= 4096 }) ?? true else {
            throw DelegationLaunchReconciliationError.invalid("result")
        }
        guard result.request.isLegacyReportRecovery ? result.phase != .bound : result.phase != .reportRecovered
        else { throw DelegationLaunchReconciliationError.conflict }
        if result.phase == .reportRecovered {
            try requireRecoveredReport(result)
        }
        if result.phase == .bound {
            guard result.launchReceiptID != nil, result.sessionID.flatMap(UUID.init(uuidString:)) != nil,
                  result.threadID?.isEmpty == false, result.runtimeIdentifier?.isEmpty == false,
                  result.processID.map({ $0 > 0 }) == true, result.processStartedAt != nil,
                  result.backendProcessID.map({ $0 > 0 }) == true, result.backendProcessStartedAt != nil else {
                throw DelegationLaunchReconciliationError.invalid("bound_runtime_proof")
            }
        }
        return try locked {
            guard let previous = try read(result.request.id), previous.request.hasSameIntent(as: result.request),
                  previous.phase == .checking else { throw DelegationLaunchReconciliationError.conflict }
            guard result.originalRestoreClaim == nil || result.originalRestoreClaim == previous.originalRestoreClaim,
                  previous.originalRestoreClaim == nil || previous.request == result.request else {
                throw DelegationLaunchReconciliationError.conflict
            }
            guard !result.request.isLegacyReportRecovery
                || (result.request == previous.request && previous.originalRestoreClaim == nil) else {
                throw DelegationLaunchReconciliationError.conflict
            }
            var result = result; result.updatedAt = Date(); result.originalRestoreClaim = previous.originalRestoreClaim
            return try write(result)
        }
    }

    func read(_ id: String) throws -> DelegationLaunchReconciliationReceipt? {
        let file = InboxReceiptRetention.file(directory: inbox.directory, prefix: Self.prefix, id: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw DelegationLaunchReconciliationError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 32769) ?? Data()
        guard data.count <= 32768 else { throw DelegationLaunchReconciliationError.invalid("receipt_size") }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let receipt = try decoder.decode(DelegationLaunchReconciliationReceipt.self, from: data)
        guard receipt.request.id == id else { throw DelegationLaunchReconciliationError.conflict }
        _ = try DelegationLaunchReconciliationRequest(
            id: id, originalDelegationID: receipt.request.originalDelegationID, caller: receipt.request.caller,
            externalAgentID: receipt.request.externalAgentID,
            purpose: receipt.request.purpose, legacyReport: receipt.request.legacyReport,
        )
        return receipt
    }

    private func requireRecoveredReport(_ result: DelegationLaunchReconciliationReceipt) throws {
        let (receipt, _) = try inbox.legacyReportReceipt(id: result.request.originalDelegationID)
        guard receipt.state == .reported, receipt.report != nil, let proof = receipt.legacyReportRecovery,
              proof.requestID == result.request.id,
              try proof.requestDigest == (LegacyReportRecoveryProvenance.digest(result.request)),
              try result.recoveredReportDigest == (LegacyReportRecoveryProvenance.digest(proof)),
              result.launchReceiptID == proof.expectation.launchReceiptID,
              result.sessionID == receipt.sessionID, result.threadID == receipt.threadID else {
            throw DelegationLaunchReconciliationError.conflict
        }
    }

    func write(_ receipt: DelegationLaunchReconciliationReceipt) throws
        -> DelegationLaunchReconciliationReceipt {
        // Epoch seconds preserve the subsecond PID birth; ISO8601's default drops it.
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        let temporary = inbox.directory.appending(path: ".launch-reconcile-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DelegationLaunchReconciliationError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        let data = try encoder.encode(receipt)
        try handle.write(contentsOf: data); try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw DelegationLaunchReconciliationError.busy }
        try synchronizeDirectory()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(DelegationLaunchReconciliationReceipt.self, from: data)
    }

    func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let descriptor = open(
            inbox.directory.appending(path: "delegation-launch-reconcile.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600,
        )
        guard descriptor >= 0 else { throw DelegationLaunchReconciliationError.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor); throw DelegationLaunchReconciliationError.busy
        }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        return try operation()
    }

    func synchronizeDirectory() throws {
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw DelegationLaunchReconciliationError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw DelegationLaunchReconciliationError.busy }
    }

    private static func key(_ id: String) throws -> String {
        guard let uuid = UUID(uuidString: id) else { throw DelegationLaunchReconciliationError.invalid("request_id") }
        return uuid.uuidString.lowercased()
    }
}
