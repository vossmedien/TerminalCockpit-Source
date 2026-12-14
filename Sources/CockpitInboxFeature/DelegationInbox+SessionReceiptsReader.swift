import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

extension DelegationInbox { // Internal: the precheck refresh writes under the same lock.
    // One short cross-process ledger lock; native delivery never runs under it.
    // Ceiling: one inbox writer at a time; per-report locks can replace it if contention is measured.
    func withHandbackLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(
            directory.appending(path: "lead-handbacks.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600,
        )
        guard descriptor >= 0 else { throw LeadHandbackError.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw LeadHandbackError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    func writeHandback(_ receipt: LeadHandbackReceipt) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(receipt)
        guard bytes.count <= 131_072 else { throw LeadHandbackError.invalid }
        let temporary = directory.appending(path: ".lead-handback-\(UUID().uuidString).tmp")
        let destination = try directory.appending(path: LeadHandbackReceipt.fileName(receipt.reportDigest))
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw LeadHandbackError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
