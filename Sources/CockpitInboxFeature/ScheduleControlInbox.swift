import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// The existing native delegation boundary carries commands, never a second schedule or timer.
public struct ScheduleControlInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "schedule-control-"
    private static let maximumReceiptBytes = 5 * 1024 * 1024

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: ScheduleControlRequest) throws -> ScheduleControlReceipt {
        try locked {
            if let existing = try read(request.id) {
                guard existing.request == request else { throw ScheduleControlError.conflict }
                return existing
            }
            // Finished receipts past the retention window move to the archive and stay readable.
            guard try InboxReceiptRetention.admit(
                receipts().map {
                    .init(id: $0.request.id, finished: [.applied, .refused].contains($0.phase), updatedAt: $0.updatedAt)
                },
                directory: inbox.directory, prefix: Self.prefix,
            ) else { throw ScheduleControlError.busy }
            let receipt = ScheduleControlReceipt(request: request, phase: .queued, updatedAt: Date())
            try write(receipt)
            return receipt
        }
    }

    public func status(id: String, caller: ScheduleControlSource) throws -> ScheduleControlReceipt {
        guard let receipt = try read(Self.key(id)), receipt.request.caller == caller else {
            throw ScheduleControlError.notFound
        }
        return receipt
    }

    /// Reading the original receipt cannot extend a completed chat's execution scope.
    public func status(
        id: String,
        coordinator: OrchestrationCoordinatorSourceBinding,
    ) throws -> ScheduleControlReceipt {
        guard let receipt = try read(Self.key(id)),
              case let .coordinator(original, _) = receipt.request.caller,
              original.sourceID == coordinator.sourceID, original.accountID == coordinator.accountID,
              original.threadID == coordinator.threadID, original.workingDirectory == coordinator.workingDirectory
        else { throw ScheduleControlError.notFound }
        return receipt
    }

    public func receipts() throws -> [ScheduleControlReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            let key = try Self.key(String(name.dropFirst(Self.prefix.count).dropLast(5)))
            // A receipt this build cannot decode (a newer build's source) blocks no other request.
            do {
                return try InboxReceiptCache.shared
                    .value(at: inbox.directory.appending(path: name)) { _ in try read(key) }
            } catch is DecodingError { return nil }
        }.sorted { $0.updatedAt < $1.updatedAt }
    }

    @discardableResult
    public func transition(
        id: String,
        expected: ScheduleControlReceipt.Phase,
        to phase: ScheduleControlReceipt.Phase,
        outputJSON: String? = nil,
        detail: String? = nil,
    ) throws -> ScheduleControlReceipt {
        guard outputJSON.map({ $0.utf8.count <= 4 * 1024 * 1024 }) ?? true,
              detail.map({ $0.utf8.count <= 8192 }) ?? true else { throw ScheduleControlError.invalid }
        return try locked {
            guard var receipt = try read(Self.key(id)), receipt.phase == expected,
                  (expected == .queued && [.applying, .refused].contains(phase))
                  || (expected == .applying && [.applied, .refused, .unknown].contains(phase))
            else { throw ScheduleControlError.conflict }
            receipt.phase = phase; receipt.updatedAt = Date(); receipt.outputJSON = outputJSON; receipt.detail = detail
            try write(receipt)
            return receipt
        }
    }

    /// A separate marker prevents an old helper from advertising an absent app consumer.
    /// Consumers accept a heartbeat for 90 s (`hasCurrentConsumer`). Each publish renames a file into
    /// the shared inbox and so changes its modification time, which empties every listing cache of
    /// that directory (`InboxListingCache`; load lab of build 1834: thousands of entries listed again
    /// after each five-second publish). A fresh heartbeat of this process is therefore kept until it
    /// is `republishAfter` old.
    static let republishAfter: TimeInterval = 30

    public func publishCapability(now: Date = Date()) throws {
        let file = inbox.directory.appending(path: ".schedule-control-v1.json")
        if let data = try? Data(contentsOf: file),
           let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           value["api_version"] as? Int == 1, value["pid"] as? Int32 == getpid(),
           let observed = value["observed_at"] as? Double,
           (0 ..< Self.republishAfter).contains(now.timeIntervalSince1970 - observed) {
            return
        }
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: [
            "api_version": 1,
            "pid": getpid(),
            "observed_at": now.timeIntervalSince1970,
        ])
        try data.write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public func hasCurrentConsumer(now: Date = Date()) -> Bool {
        let file = inbox.directory.appending(path: ".schedule-control-v1.json")
        guard let data = try? Data(contentsOf: file),
              let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              value["api_version"] as? Int == 1, let pid = value["pid"] as? Int32,
              let observed = value["observed_at"] as? Double,
              now.timeIntervalSince1970 - observed < 90, ProcessAncestry.isRunning(pid, startedAt: nil)
        else { return false }
        return true
    }

    private func read(_ id: String) throws -> ScheduleControlReceipt? {
        let file = InboxReceiptRetention.file(directory: inbox.directory, prefix: Self.prefix, id: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ScheduleControlError.busy }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumReceiptBytes + 1) ?? Data()
        guard data.count <= Self.maximumReceiptBytes else { throw ScheduleControlError.invalid }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(ScheduleControlReceipt.self, from: data)
        guard receipt.request.id == id else { throw ScheduleControlError.conflict }
        _ = try ScheduleControlRequest(
            apiVersion: receipt.request.apiVersion, id: id, caller: receipt.request.caller,
            operation: receipt.request.operation, payloadJSON: receipt.request.payloadJSON,
            origin: receipt.request.origin,
        )
        return receipt
    }

    private func write(_ receipt: ScheduleControlReceipt) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        guard data.count <= Self.maximumReceiptBytes else { throw ScheduleControlError.invalid }
        let file = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let temporary = inbox.directory.appending(path: ".schedule-control-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ScheduleControlError.busy }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data); try handle.synchronize()
        guard rename(temporary.path, file.path) == 0 else { throw ScheduleControlError.busy }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let file = inbox.directory.appending(path: ".schedule-control.lock")
        let fd = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ScheduleControlError.busy }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ScheduleControlError.busy }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private static func key(_ id: String) throws -> String {
        guard let uuid = UUID(uuidString: id) else { throw ScheduleControlError.invalid }
        return uuid.uuidString.lowercased()
    }
}
