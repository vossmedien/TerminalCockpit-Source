import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Durable compare-and-swap receipts; an interrupted moving claim must become unknown, never replay.
public struct SessionProjectMoveInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "session-project-move-"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: SessionProjectMoveControlRequest) throws -> SessionProjectMoveReceipt {
        try request.validate()
        return try locked {
            if let existing = try read(request.id) {
                guard existing.request.hasSameIntent(as: request) else { throw SessionProjectMoveInboxError.conflict }
                return existing
            }
            // Only refused moves are archived: moved receipts remain the session's routing chain.
            guard try InboxReceiptRetention.admit(
                receipts().map { .init(id: $0.request.id, finished: $0.phase == .refused, updatedAt: $0.updatedAt) },
                directory: inbox.directory, prefix: Self.prefix,
            ) else { throw SessionProjectMoveInboxError.invalid("receipt_capacity") }
            return try write(.init(request: request, phase: .queued, updatedAt: Date(), proof: nil, detail: nil))
        }
    }

    public func status(id: String) throws -> SessionProjectMoveReceipt {
        guard let receipt = try read(Self.key(id)) else { throw SessionProjectMoveInboxError.notFound }
        return receipt
    }

    public func receipts() throws -> [SessionProjectMoveReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            return try read(Self.key(String(name.dropFirst(Self.prefix.count).dropLast(5))))
        }.sorted { $0.updatedAt < $1.updatedAt }
    }

    /// Call from an off-main load boundary. Official external writes can only add queued requests.
    public func evidence() throws -> SessionProjectMoveEvidence {
        let moves = try receipts()
        let names = FileManager.default.fileExists(atPath: inbox.directory.path)
            ? try InboxListingCache.shared.names(in: inbox.directory) : []
        let delegations = Set(moves.compactMap(\.sourceHandoffIntentID).compactMap { intent in
            intent.hasPrefix("worker-handoff:") ? String(intent.dropFirst("worker-handoff:".count)) : nil
        })
        let reported = Dictionary(uniqueKeysWithValues: delegations.compactMap { delegation in
            inbox.externalReceipt(id: delegation).map { (delegation, $0) }
        })
        return .init(receipts: moves, reported: reported, pendingReports: names)
    }

    public func transition(
        id: String, expected: SessionProjectMovePhase, to phase: SessionProjectMovePhase,
        proof: SessionProjectMoveProof? = nil, detail: String? = nil,
        sourceLaunchReceiptID: UUID? = nil, sourceAssignmentSHA256: String? = nil,
        sourceHandoffIntentID: String? = nil,
    ) throws -> SessionProjectMoveReceipt {
        let key = try Self.key(id)
        return try locked {
            guard var receipt = try read(key) else { throw SessionProjectMoveInboxError.notFound }
            guard receipt.phase == expected, Self.allows(expected, phase) else {
                throw SessionProjectMoveInboxError.conflict
            }
            receipt.phase = phase; receipt.updatedAt = Date(); receipt.proof = proof; receipt.detail = detail
            if sourceLaunchReceiptID != nil || sourceAssignmentSHA256 != nil || sourceHandoffIntentID != nil {
                guard expected == .queued, phase == .moving else { throw SessionProjectMoveInboxError.conflict }
                receipt.sourceLaunchReceiptID = sourceLaunchReceiptID; receipt
                    .sourceAssignmentSHA256 = sourceAssignmentSHA256
                receipt.sourceHandoffIntentID = sourceHandoffIntentID
            }
            if phase == .moved {
                let previous = try receipts().compactMap(\.completionOrdinal).max() ?? 0
                guard previous < Int.max else { throw SessionProjectMoveInboxError.invalid("receipt_capacity") }
                receipt.completionOrdinal = previous + 1
            }
            return try write(receipt)
        }
    }

    private func read(_ id: String) throws -> SessionProjectMoveReceipt? {
        let file = InboxReceiptRetention.file(directory: inbox.directory, prefix: Self.prefix, id: id)
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                return nil
            }
            throw SessionProjectMoveInboxError.busy
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw SessionProjectMoveInboxError.invalid("receipt_file")
        }
        let data = try handle.read(upToCount: 65537) ?? Data()
        guard data.count <= 65536 else { throw SessionProjectMoveInboxError.invalid("receipt_size") }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(SessionProjectMoveReceipt.self, from: data)
        try receipt.validate()
        guard receipt.request.id == id else { throw SessionProjectMoveInboxError.conflict }
        return receipt
    }

    private func write(_ receipt: SessionProjectMoveReceipt) throws -> SessionProjectMoveReceipt {
        try receipt.validate()
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        guard data.count <= 65536 else { throw SessionProjectMoveInboxError.invalid("receipt_size") }
        let temporary = inbox.directory.appending(path: ".session-project-move-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw SessionProjectMoveInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data); try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw SessionProjectMoveInboxError.busy }
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw SessionProjectMoveInboxError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw SessionProjectMoveInboxError.busy }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionProjectMoveReceipt.self, from: data)
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let descriptor = open(
            inbox.directory.appending(path: "session-project-move.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600,
        )
        guard descriptor >= 0 else { throw SessionProjectMoveInboxError.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw SessionProjectMoveInboxError.busy
        }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        return try operation()
    }

    private static func key(_ id: String) throws -> String {
        guard let value = UUID(uuidString: id) else { throw SessionProjectMoveInboxError.invalid("request_id") }
        return value.uuidString.lowercased()
    }

    private static func allows(_ from: SessionProjectMovePhase, _ to: SessionProjectMovePhase) -> Bool {
        switch (from, to) {
        case (.queued, .moving), (.queued, .refused),
             (.moving, .moved), (.moving, .refused), (.moving, .unknown): true
        default: false
        }
    }
}
