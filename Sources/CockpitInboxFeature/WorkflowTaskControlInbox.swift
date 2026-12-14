import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

public enum WorkflowTaskControlPhase: String, Codable, Sendable {
    case queued, applying, archived, restored, failed, unknown
}

/// A durable workflow-task intent: archive of a completed Goal, or the reversible orphan archive.
public protocol WorkflowControlIntent: Codable, Equatable, Sendable {
    static var inboxPrefix: String { get }
    var id: String { get }
    var caller: OrchestratorMessageCaller { get }
    func validate() throws
    func hasSameIntent(as other: Self) -> Bool
}

public struct WorkflowControlReceipt<Request: WorkflowControlIntent>: Codable, Equatable, Sendable {
    public let request: Request
    public var phase: WorkflowTaskControlPhase
    public var updatedAt: Date
    public var detail: String?
}

public typealias WorkflowTaskControlReceipt = WorkflowControlReceipt<WorkflowTaskControlRequest>
public typealias WorkflowTaskControlInbox = WorkflowControlInbox<WorkflowTaskControlRequest>
public typealias WorkflowOrphanControlReceipt = WorkflowControlReceipt<WorkflowOrphanControlRequest>
public typealias WorkflowOrphanControlInbox = WorkflowControlInbox<WorkflowOrphanControlRequest>

/// Durable single-intent inbox using the existing session-control persistence contract.
public struct WorkflowControlInbox<Request: WorkflowControlIntent>: Sendable {
    private let inbox: DelegationInbox
    private static var prefix: String {
        Request.inboxPrefix
    }

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: Request) throws -> WorkflowControlReceipt<Request> {
        try request.validate()
        return try locked {
            if let existing = try read(request.id) {
                guard existing.request.hasSameIntent(as: request) else { throw WorkflowTaskControlError.conflict }
                return existing
            }
            // Both archive kinds share cockpit_tasks status and this writer lock. A UUID must
            // retain one intent across kinds so status cannot select another operation's receipt.
            for prefix in [WorkflowTaskControlRequest.inboxPrefix, WorkflowOrphanControlRequest.inboxPrefix]
                where prefix != Self.prefix {
                guard !FileManager.default.fileExists(atPath: inbox.directory
                    .appending(path: prefix + request.id + ".json").path) else {
                    throw WorkflowTaskControlError.conflict
                }
            }
            let now = Date()
            let receipt = WorkflowControlReceipt(
                request: request, phase: .queued, updatedAt: now, detail: nil,
            )
            try write(receipt)
            return receipt
        }
    }

    public func status(id: String, caller: OrchestratorMessageCaller) throws -> WorkflowControlReceipt<Request> {
        guard let receipt = try read(Self.key(id)), receipt.request.caller == caller else {
            throw WorkflowTaskControlError.notFound
        }
        return receipt
    }

    /// Consumer-only lookup. Public MCP status always requires the original caller tuple.
    public func receipt(id: String) throws -> WorkflowControlReceipt<Request>? {
        try read(Self.key(id))
    }

    /// A claimed intent is never automatically replayed, including after consumer restart.
    public func transition(
        id: String, expected: WorkflowTaskControlPhase, to phase: WorkflowTaskControlPhase, detail: String? = nil,
    ) throws -> WorkflowControlReceipt<Request> {
        guard detail.map({ $0.utf8.count <= 8192 }) ?? true else {
            throw WorkflowTaskControlError.invalid("detail")
        }
        let key = try Self.key(id)
        return try locked {
            guard var receipt = try read(key) else { throw WorkflowTaskControlError.notFound }
            guard receipt.phase == expected,
                  Self.allows(expected, phase) else { throw WorkflowTaskControlError.conflict }
            receipt.phase = phase; receipt.updatedAt = Date(); receipt.detail = detail
            try write(receipt)
            return receipt
        }
    }

    public func receipts() throws -> [WorkflowControlReceipt<Request>] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        // One listing per revision of the shared inbox serves every kind (TC#90); a new or rewritten
        // receipt changes that revision, so the stop gate sees it on its next pass as before.
        return try InboxListingCache.shared.receipts(in: inbox.directory, kind: Self.prefix) {
            try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
                guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
                let key = try Self.key(String(name.dropFirst(Self.prefix.count).dropLast(5)))
                return try InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in
                    try read(key)
                }
            }.sorted { $0.updatedAt < $1.updatedAt }
        }
    }

    private func read(_ id: String) throws -> WorkflowControlReceipt<Request>? {
        let file = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(WorkflowControlReceipt<Request>.self, from: Data(contentsOf: file))
        try receipt.request.validate()
        return receipt
    }

    private func write(_ receipt: WorkflowControlReceipt<Request>) throws {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let temporary = inbox.directory.appending(path: ".workflow-task-control-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw WorkflowTaskControlError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: encoder.encode(receipt)); try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw WorkflowTaskControlError.busy }
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw WorkflowTaskControlError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw WorkflowTaskControlError.busy }
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let descriptor = open(
            inbox.directory.appending(path: "workflow-task-control.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600,
        )
        guard descriptor >= 0 else { throw WorkflowTaskControlError.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw WorkflowTaskControlError.busy
        }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        return try operation()
    }

    private static func key(_ id: String) throws -> String {
        guard let value = UUID(uuidString: id) else { throw WorkflowTaskControlError.invalid("request_id") }
        return value.uuidString.lowercased()
    }

    private static func allows(_ from: WorkflowTaskControlPhase, _ to: WorkflowTaskControlPhase) -> Bool {
        switch (from, to) {
        case (.queued, .applying), (.queued, .failed), (.applying, .archived), (.applying, .restored),
             (.applying, .failed), (.applying, .unknown): true
        default: false
        }
    }
}
