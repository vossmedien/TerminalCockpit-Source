import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

extension DelegationLaunchReconciliationInbox {
    /// A claim survives every uncertain outcome; it never grants another launch or initial input.
    public func claimOriginalRestore(
        _ request: DelegationLaunchReconciliationRequest, launch: NativeInstructionReceipt, bindingDigest: String,
    ) throws {
        let claim = try DelegationLaunchRestoreClaim(request: request, launch: launch, bindingDigest: bindingDigest)
        try locked {
            var receipt = try checkingRestore(request)
            guard try originalRestoreClaim(for: launch) == nil
            else { throw DelegationLaunchReconciliationError.conflict }
            receipt.originalRestoreClaim = claim
            _ = try write(receipt)
            try writeOriginalRestoreClaim(claim)
            guard try readOriginalRestoreClaim(request.originalDelegationID) == claim,
                  try checkingRestore(request).originalRestoreClaim == claim else {
                throw DelegationLaunchReconciliationError.conflict
            }
        }
    }

    public func requireOriginalRestoreClaim(
        _ request: DelegationLaunchReconciliationRequest, launch: NativeInstructionReceipt, bindingDigest: String,
    ) throws {
        _ = try DelegationLaunchRestoreClaim(request: request, launch: launch, bindingDigest: bindingDigest)
        try readRestoreLocked {
            guard let claim = try readOriginalRestoreClaim(request.originalDelegationID),
                  claim.request == request, claim.bindingDigest == bindingDigest, claim.matches(launch),
                  try checkingRestore(request).originalRestoreClaim == claim,
                  try originalRestoreClaim(for: launch) == claim else {
                throw DelegationLaunchReconciliationError.conflict
            }
        }
    }

    /// A receipt marker also holds the brief when publication was interrupted or the sidecar is lost.
    public func holdsOriginalBrief(_ launch: NativeInstructionReceipt) throws -> Bool {
        try readRestoreLocked(allowMissing: true) { try originalRestoreClaim(for: launch) != nil }
    }

    private func originalRestoreClaim(for launch: NativeInstructionReceipt) throws -> DelegationLaunchRestoreClaim? {
        guard launch.intentID.hasPrefix("worker-handoff:") else { return nil }
        let original = String(launch.intentID.dropFirst("worker-handoff:".count))
        guard original.utf8.count == 8,
              original.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else { return nil }
        var marked: DelegationLaunchRestoreClaim?
        // At most 512 receipts; index these markers in this inbox if dispatch cost becomes material.
        for receipt in try receipts() {
            guard let claim = receipt.originalRestoreClaim else { continue }
            try validateRestoreClaim(claim)
            guard claim.request == receipt.request else { throw DelegationLaunchReconciliationError.conflict }
            guard claim.request.intentID == launch.intentID else { continue }
            guard claim.matches(launch), marked == nil || marked == claim else {
                throw DelegationLaunchReconciliationError.conflict
            }
            marked = claim
        }
        guard let claim = try readOriginalRestoreClaim(original) else { return marked }
        guard claim.matches(launch), marked == nil || marked == claim else {
            throw DelegationLaunchReconciliationError.conflict
        }
        return claim
    }

    private func checkingRestore(
        _ request: DelegationLaunchReconciliationRequest,
    ) throws -> DelegationLaunchReconciliationReceipt {
        guard let receipt = try read(request.id), receipt.request == request, receipt.phase == .checking else {
            throw DelegationLaunchReconciliationError.conflict
        }
        return receipt
    }

    private func validateRestoreClaim(_ claim: DelegationLaunchRestoreClaim) throws {
        let request = try DelegationLaunchReconciliationRequest(
            id: claim.request.id, originalDelegationID: claim.request.originalDelegationID,
            caller: claim.request.caller,
            createdAt: claim.request.createdAt, externalAgentID: claim.request.externalAgentID,
        )
        guard request == claim.request, claim.launchRevision >= 0,
              [claim.bindingDigest, claim.contractDigest, claim.payloadDigest].allSatisfy({
                  $0.utf8.count == 64 && $0.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
              }) else { throw DelegationLaunchReconciliationError.conflict }
    }

    private func readRestoreLocked<T>(allowMissing: Bool = false, _ operation: () throws -> T) throws -> T {
        let descriptor = open(
            inbox.directory.appending(path: "delegation-launch-reconcile.lock").path,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,
        )
        guard descriptor >= 0 else {
            if allowMissing, errno == ENOENT {
                return try operation()
            }
            throw DelegationLaunchReconciliationError.busy
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { throw DelegationLaunchReconciliationError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private func originalRestoreURL(_ original: String) -> URL {
        inbox.directory.appending(path: "delegation-launch-reconcile-" + original + ".restore-claim")
    }

    private func readOriginalRestoreClaim(_ original: String) throws -> DelegationLaunchRestoreClaim? {
        let descriptor = open(originalRestoreURL(original).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                return nil
            }
            throw DelegationLaunchReconciliationError.busy
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 32768 else {
            throw DelegationLaunchReconciliationError.invalid("restore_claim_file")
        }
        let data = try handle.read(upToCount: 32769) ?? Data()
        guard data.count == Int(info.st_size)
        else { throw DelegationLaunchReconciliationError.invalid("restore_claim_size") }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let claim = try decoder.decode(DelegationLaunchRestoreClaim.self, from: data)
        try validateRestoreClaim(claim)
        return claim
    }

    private func writeOriginalRestoreClaim(_ claim: DelegationLaunchRestoreClaim) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(claim)
        guard data.count <= 32768 else { throw DelegationLaunchReconciliationError.invalid("restore_claim_size") }
        let temporary = inbox.directory.appending(path: ".launch-restore-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DelegationLaunchReconciliationError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data); try handle.synchronize()
        // link publishes atomically without replacing an earlier claim, including malformed ones.
        guard link(temporary.path, originalRestoreURL(claim.request.originalDelegationID).path) == 0 else {
            throw errno == EEXIST ? DelegationLaunchReconciliationError.conflict : .busy
        }
        guard unlink(temporary.path) == 0 else { throw DelegationLaunchReconciliationError.busy }
        try synchronizeDirectory()
    }
}
