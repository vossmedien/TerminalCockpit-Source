import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// A durable, exact-bound reopen request. The consumer owns authorization and the original restore.
public struct SessionReopenRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let sessionID: String
    public let accountID: String
    /// An existing native thread is mandatory; reopen never creates one.
    public let expectedThreadID: String?
    public let expectedWorkingDirectory: String
    public let repairDirectory: String?
    public let releaseSessionLatch: Bool
    /// Absent for the local operator CLI; MCP callers retain their authenticated native binding.
    public let caller: OrchestratorMessageCaller?
    public let delegationID: String?
    public private(set) var resumeGoalCreatedAt: Int64?
    public private(set) var resumeGoalObjectiveSHA256: String?
    public private(set) var scheduledGoalResume: ScheduledGoalResumeGrant?
    public internal(set) var ownerHandback: OwnerHandbackGoalResume?
    public let createdAt: Date
    /// Where the request came from (`ControlOrigin`), always named; old files without it: `.legacy`, ORIGIN_MISSING.
    public let origin: ControlOrigin

    public init(
        id: String, sessionID: String, accountID: String, expectedThreadID: String?,
        expectedWorkingDirectory: String, repairDirectory: String? = nil,
        releaseSessionLatch: Bool = false, createdAt: Date = Date(),
        caller: OrchestratorMessageCaller? = nil, delegationID: String? = nil, origin: ControlOrigin,
    ) throws {
        guard let id = UUID(uuidString: id), let session = UUID(uuidString: sessionID),
              let account = UUID(uuidString: accountID), expectedThreadID.map(Self.validThreadID) == true,
              Self.validPath(expectedWorkingDirectory), repairDirectory.map(Self.validPath) ?? true else {
            throw SessionReopenInboxError.invalid("request")
        }
        if let caller {
            guard caller.isManaged, UUID(uuidString: caller.accountID) != nil,
                  Self.validThreadID(caller.threadID), Self.validPath(caller.cwd), repairDirectory == nil,
                  delegationID.map(Self.validThreadID) ?? true else {
                throw SessionReopenInboxError.invalid("caller")
            }
        } else if delegationID != nil {
            throw SessionReopenInboxError.invalid("caller")
        }
        self.id = id.uuidString.lowercased()
        self.sessionID = session.uuidString.lowercased()
        self.accountID = account.uuidString.lowercased()
        self.expectedThreadID = expectedThreadID
        self.expectedWorkingDirectory = expectedWorkingDirectory
        self.repairDirectory = repairDirectory
        self.releaseSessionLatch = releaseSessionLatch
        self.caller = caller
        self.delegationID = delegationID
        self.createdAt = createdAt
        self.origin = origin
    }

    public func resumingGoal(createdAt: Int64, objectiveSHA256: String) throws -> Self {
        guard createdAt > 0, objectiveSHA256.count == 64,
              objectiveSHA256.allSatisfy({ "0123456789abcdef".contains($0) }),
              repairDirectory == nil, !releaseSessionLatch else {
            throw SessionReopenInboxError.invalid("resume_goal_binding")
        }
        var request = self
        request.resumeGoalCreatedAt = createdAt
        request.resumeGoalObjectiveSHA256 = objectiveSHA256
        return request
    }

    public func authorizingScheduledResume(_ grant: ScheduledGoalResumeGrant) throws -> Self {
        try grant.validate()
        guard let created = resumeGoalCreatedAt, created > 0, let digest = resumeGoalObjectiveSHA256,
              digest.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }),
              id == grant.requestID.uuidString.lowercased(), caller == nil, delegationID == nil, ownerHandback == nil,
              repairDirectory == nil, !releaseSessionLatch,
              UUID(uuidString: sessionID) == grant.backendIdentity.sessionID.rawValue,
              UUID(uuidString: accountID) == grant.backendIdentity.accountID.rawValue,
              expectedThreadID == grant.backendIdentity.threadID, Self.validPath(expectedWorkingDirectory),
              createdAt.timeIntervalSince1970.isFinite,
              scheduledGoalResume == nil || scheduledGoalResume == grant else {
            throw SessionReopenInboxError.invalid("scheduled_goal_resume")
        }
        var request = self; request.scheduledGoalResume = grant
        return request
    }

    /// Creation time is deliberately not an idempotency input.
    public func hasSameIntent(as other: Self) -> Bool {
        id == other.id && sessionID == other.sessionID && accountID == other.accountID
            && expectedThreadID == other.expectedThreadID
            && expectedWorkingDirectory == other.expectedWorkingDirectory
            && repairDirectory == other.repairDirectory && releaseSessionLatch == other.releaseSessionLatch
            && resumeGoalCreatedAt == other.resumeGoalCreatedAt
            && resumeGoalObjectiveSHA256 == other.resumeGoalObjectiveSHA256
            && scheduledGoalResume == other.scheduledGoalResume && ownerHandback == other.ownerHandback
            && caller == other.caller && delegationID == other.delegationID && origin == other.origin
    }

    private static func validPath(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !value.contains { $0.isNewline || $0 == "\0" }
    }

    private static func validThreadID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && !value.contains { $0.isNewline || $0 == "\0" }
    }
}

public struct SessionReopenReceipt: Codable, Equatable, Sendable {
    public let request: SessionReopenRequest
    public var phase: SessionReopenPhase
    public var updatedAt: Date
    public var runtimeIdentifier: String?
    public var processID: Int32?
    public var processStartedAt: Date?
    public var workingDirectory: String?
    public var detail: String?

    /// `unknown` stays live: its outcome is uncertain and must never be forgotten.
    public var isFinished: Bool {
        [.opened, .noOp, .refused].contains(phase)
    }
}

public enum SessionReopenInboxError: LocalizedError, Equatable {
    case invalid(String), conflict, notFound, busy

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: \(field)"
        case .conflict: "REQUEST_CONFLICT: request_id belongs to another reopen intent or state."
        case .notFound: "REQUEST_NOT_FOUND: no reopen receipt exists."
        case .busy: "REQUEST_BUSY: retry the same request_id."
        }
    }
}

/// Atomic request/receipt store. A crash while opening becomes unknown and is never replayed.
public struct SessionReopenInbox: Sendable {
    private let inbox: DelegationInbox
    private let prefix: String
    private let resumesGoal: Bool

    public init(inbox: DelegationInbox, resumesGoal: Bool = false) {
        self.inbox = inbox
        self.resumesGoal = resumesGoal
        prefix = resumesGoal ? "session-resume-goal-" : "session-reopen-"
    }

    public func submit(_ request: SessionReopenRequest) throws -> SessionReopenReceipt {
        guard (request.resumeGoalCreatedAt != nil) == resumesGoal else {
            throw SessionReopenInboxError.invalid("operation")
        }
        if let handback = request.ownerHandback {
            _ = try request.bindingOwnerHandback(handback)
        }
        if let grant = request.scheduledGoalResume {
            _ = try request.authorizingScheduledResume(grant)
        }
        return try locked {
            if let existing = try read(request.id) {
                guard existing.request.hasSameIntent(as: request) else { throw SessionReopenInboxError.conflict }
                return existing
            }
            // Finished receipts past the retention window move to the archive and stay readable.
            guard try InboxReceiptRetention.admit(
                receipts().map { .init(id: $0.request.id, finished: $0.isFinished, updatedAt: $0.updatedAt) },
                directory: inbox.directory, prefix: prefix,
            ) else { throw SessionReopenInboxError.invalid("receipt_capacity") }
            let receipt = SessionReopenReceipt(
                request: request, phase: .queued, updatedAt: Date(), runtimeIdentifier: nil, processID: nil,
                processStartedAt: nil, workingDirectory: nil, detail: nil,
            )
            return try write(receipt)
        }
    }

    public func status(id: String) throws -> SessionReopenReceipt {
        guard let receipt = try read(Self.key(id)) else { throw SessionReopenInboxError.notFound }
        return receipt
    }

    /// Durable compare-and-swap. `opening` may only become a terminal uncertain outcome.
    public func transition(
        id: String, expected: SessionReopenPhase, to phase: SessionReopenPhase,
        runtimeIdentifier: String? = nil, processID: Int32? = nil, processStartedAt: Date? = nil,
        workingDirectory: String? = nil, detail: String? = nil,
    ) throws -> SessionReopenReceipt {
        guard detail.map({ $0.utf8.count <= 8192 }) ?? true else {
            throw SessionReopenInboxError.invalid("result")
        }
        return try locked {
            guard var receipt = try read(Self.key(id)) else { throw SessionReopenInboxError.notFound }
            guard receipt.phase == expected,
                  Self.allows(expected, phase) else { throw SessionReopenInboxError.conflict }
            receipt.phase = phase; receipt.updatedAt = Date(); receipt.processID = processID
            receipt.runtimeIdentifier = runtimeIdentifier
            receipt.processStartedAt = processStartedAt; receipt.workingDirectory = workingDirectory
            receipt.detail = detail
            return try write(receipt)
        }
    }

    /// Only the native writer's pre-send proof may release an opening fence. Uncertain writes
    /// remain unknown; this never replays a sent command or changes the original authority.
    public func deferOwnerHandback(id: String, reason: String, provenUnsent: Bool = false) throws {
        guard reason.utf8.count <= 8192 else { throw SessionReopenInboxError.invalid("result") }
        try locked {
            guard var receipt = try read(Self.key(id)), receipt.request.ownerHandback != nil,
                  receipt.phase == .queued || (provenUnsent && receipt.phase == .opening)
            else { throw SessionReopenInboxError.conflict }
            guard receipt.phase != .queued || receipt.detail != reason else { return }
            receipt.phase = .queued; receipt.detail = reason; receipt.updatedAt = Date()
            _ = try write(receipt)
        }
    }

    public func receipts() throws -> [SessionReopenReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(".json") else { return nil }
            let key = try Self.key(String(name.dropFirst(prefix.count).dropLast(5)))
            return try InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in try read(key) }
        }.sorted { $0.updatedAt < $1.updatedAt }
    }

    private func read(_ id: String) throws -> SessionReopenReceipt? {
        let file = InboxReceiptRetention.file(directory: inbox.directory, prefix: prefix, id: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw SessionReopenInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 65537) ?? Data()
        guard data.count <= 65536 else { throw SessionReopenInboxError.invalid("receipt_size") }
        let receipt = try decoder.decode(SessionReopenReceipt.self, from: data)
        guard receipt.request.id == id else { throw SessionReopenInboxError.conflict }
        if let handback = receipt.request.ownerHandback {
            guard resumesGoal else { throw SessionReopenInboxError.invalid("operation") }
            _ = try receipt.request.bindingOwnerHandback(handback)
        }
        if let grant = receipt.request.scheduledGoalResume {
            guard resumesGoal else { throw SessionReopenInboxError.invalid("operation") }
            _ = try receipt.request.authorizingScheduledResume(grant)
        }
        return receipt
    }

    private func write(_ receipt: SessionReopenReceipt) throws -> SessionReopenReceipt {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let temporary = inbox.directory.appending(path: ".session-reopen-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: prefix + receipt.request.id + ".json")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw SessionReopenInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        let data = try encoder.encode(receipt)
        try handle.write(contentsOf: data); try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw SessionReopenInboxError.busy }
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw SessionReopenInboxError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw SessionReopenInboxError.busy }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionReopenReceipt.self, from: data)
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let lock = inbox.directory.appending(path: "session-reopen.lock").path
        let descriptor = open(lock, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw SessionReopenInboxError.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw SessionReopenInboxError.busy
        }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        return try operation()
    }

    private static func key(_ id: String) throws -> String {
        guard let value = UUID(uuidString: id) else { throw SessionReopenInboxError.invalid("request_id") }
        return value.uuidString.lowercased()
    }

    private static func allows(_ from: SessionReopenPhase, _ to: SessionReopenPhase) -> Bool {
        switch (from, to) {
        case (.queued, .opening), (.queued, .refused), (.queued, .noOp),
             (.opening, .opened), (.opening, .noOp), (.opening, .refused), (.opening, .unknown): true
        default: false
        }
    }
}
