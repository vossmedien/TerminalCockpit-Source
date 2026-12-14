import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Uses the existing delegation directory and atomic receipt convention; IDs are never evicted.
public struct BulkGoalResumeInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "bulk-goal-resume-"
    // Ceiling: one manifest per sweep, bounded to 16 MiB. Split manifests if this is outgrown.
    private static let maximumBytes = 16 * 1024 * 1024

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: BulkGoalResumeRequest) throws -> BulkGoalResumeReceipt {
        try locked {
            if let receipt = try read(request.id) {
                guard receipt.request == request else { throw SessionReopenInboxError.conflict }
                return receipt
            }
            return try write(BulkGoalResumeReceipt(request: request))
        }
    }

    public func status(id: String) throws -> BulkGoalResumeReceipt {
        guard let uuid = UUID(uuidString: id), let receipt = try read(uuid.uuidString.lowercased()) else {
            throw SessionReopenInboxError.notFound
        }
        return receipt
    }

    /// CAS prevents a stale app task from overwriting another consumer's progress.
    public func save(
        _ receipt: BulkGoalResumeReceipt, replacing previous: BulkGoalResumeReceipt,
    ) throws -> BulkGoalResumeReceipt {
        try locked {
            guard receipt.request == previous.request, try read(previous.request.id) == previous else {
                throw SessionReopenInboxError.conflict
            }
            var next = receipt
            next.updatedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            return try write(next)
        }
    }

    public func receipts() throws -> [BulkGoalResumeReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            // Decoded again only after the file changed; a missing one still fails as `status` does.
            let receipt = try InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in
                try status(id: String(name.dropFirst(Self.prefix.count).dropLast(5)))
            }
            guard let receipt else { throw SessionReopenInboxError.notFound }
            return receipt
        }.sorted { $0.acceptedAt < $1.acceptedAt }
    }

    private func read(_ id: String) throws -> BulkGoalResumeReceipt? {
        let file = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw SessionReopenInboxError.busy }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard data.count <= Self.maximumBytes else { throw SessionReopenInboxError.invalid("bulk_receipt_size") }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(BulkGoalResumeReceipt.self, from: data)
        guard receipt.request.id == id else { throw SessionReopenInboxError.conflict }
        return receipt
    }

    private func write(_ receipt: BulkGoalResumeReceipt) throws -> BulkGoalResumeReceipt {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        guard data.count <= Self.maximumBytes else { throw SessionReopenInboxError.invalid("bulk_receipt_size") }
        let temporary = inbox.directory.appending(path: ".bulk-goal-resume-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SessionReopenInboxError.busy }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data); try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw SessionReopenInboxError.busy }
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw SessionReopenInboxError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw SessionReopenInboxError.busy }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BulkGoalResumeReceipt.self, from: data)
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let fd = open(
            inbox.directory.appending(path: "bulk-goal-resume.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600,
        )
        guard fd >= 0 else { throw SessionReopenInboxError.busy }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw SessionReopenInboxError.busy }
        defer { flock(fd, LOCK_UN); close(fd) }
        return try action()
    }
}
