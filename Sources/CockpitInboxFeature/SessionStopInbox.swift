import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// A durable, tile-scoped stop request. The consumer owns authorization and the actual stop.
public struct SessionStopRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let sessionID: String
    public let accountID: String
    /// `nil` means that the caller explicitly supplied `--thread none`.
    public let expectedThreadID: String?
    /// Missing in older receipts means stop without closing the tile.
    public let closesTile: Bool?
    public let caller: SessionInsightHints?
    public let sourceThreadID: String?
    public let createdAt: Date
    /// Where the request came from (`ControlOrigin`), always named; old files without it: `.legacy`, ORIGIN_MISSING.
    public let origin: ControlOrigin

    public init(
        id: String, sessionID: String, accountID: String, expectedThreadID: String?,
        caller: SessionInsightHints? = nil, sourceThreadID: String? = nil, createdAt: Date = Date(),
        closesTile: Bool = false, origin: ControlOrigin,
    ) throws {
        guard let id = UUID(uuidString: id), let session = UUID(uuidString: sessionID),
              let account = UUID(uuidString: accountID),
              expectedThreadID.map(Self.validThreadID) ?? true,
              caller == nil || sourceThreadID.map(Self.validThreadID) == true else {
            throw SessionStopInboxError.invalid("request")
        }
        self.id = id.uuidString.lowercased()
        self.sessionID = session.uuidString.lowercased()
        self.accountID = account.uuidString.lowercased()
        self.expectedThreadID = expectedThreadID
        self.closesTile = closesTile ? true : nil
        self.caller = caller
        self.sourceThreadID = sourceThreadID
        self.createdAt = createdAt
        self.origin = origin
    }

    /// Creation time is deliberately not an idempotency input.
    public func hasSameIntent(as other: Self) -> Bool {
        id == other.id && sessionID == other.sessionID && accountID == other.accountID
            && expectedThreadID == other.expectedThreadID && sourceThreadID == other.sourceThreadID
            && (closesTile == true) == (other.closesTile == true)
            && caller?.sessionID == other.caller?.sessionID && caller?.accountID == other.caller?.accountID
            && caller?.workingDirectory == other.caller?.workingDirectory && origin == other.origin
    }

    private static func validThreadID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && !value.contains { $0.isNewline || $0 == "\0" }
    }
}

public enum SessionStopPhase: String, Codable, Sendable {
    case queued, stopping, stopped, closed, failed, unknown
}

/// A privacy-preserving projection of one failed bounded stop action.
///
/// The action binding is deliberately stored only as a SHA-256 digest. It can correlate a retry
/// with the same action without exposing account, session, path or thread identifiers in a receipt.
public struct SessionStopFailureDiagnostic: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case persistence
        case discovery
        case action
    }

    public enum ActionKind: String, Codable, Sendable {
        case producer
        case frontend
        case backend
        case childJob
    }

    public let stage: Stage
    public let actionKind: ActionKind?
    public let actionBindingSHA256: String?
    /// A sanitized Swift error type name. Never an error body.
    public let errorType: String

    public init(
        stage: Stage, actionKind: ActionKind?, actionBindingSHA256: String?, errorType: String,
    ) {
        self.stage = stage
        self.actionKind = actionKind
        self.actionBindingSHA256 = actionBindingSHA256
        self.errorType = errorType
    }

    fileprivate var isValid: Bool {
        guard !errorType.isEmpty, errorType.utf8.count <= 160,
              errorType.unicodeScalars.allSatisfy({
                  $0.value == 46 || $0.value == 95 || $0.value == 36
                      || (48 ... 57).contains($0.value) || (65 ... 90).contains($0.value)
                      || (97 ... 122).contains($0.value)
              })
        else { return false }
        guard let actionKind else { return actionBindingSHA256 == nil }
        return !actionKind.rawValue.isEmpty && actionBindingSHA256?.count == 64
            && actionBindingSHA256?.allSatisfy { "0123456789abcdef".contains($0) } == true
    }
}

public struct SessionStopReceipt: Codable, Equatable, Sendable {
    public let request: SessionStopRequest
    public var phase: SessionStopPhase
    public var updatedAt: Date
    public var stopped: Int
    public var failed: Int
    public var detail: String?
    /// Nil means a pre-diagnostic receipt or a failure before action discovery.
    public var failureDiagnostics: [SessionStopFailureDiagnostic]?
}

public enum SessionStopInboxError: LocalizedError, Equatable {
    case invalid(String), conflict, notFound, busy

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: \(field)"
        case .conflict: "REQUEST_CONFLICT: request_id belongs to another stop intent or state."
        case .notFound: "REQUEST_NOT_FOUND: no stop receipt exists."
        case .busy: "REQUEST_BUSY: retry the same request_id."
        }
    }
}

/// Atomic request/receipt store. A crash while stopping becomes unknown and is never replayed.
public struct SessionStopInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "session-stop-"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: SessionStopRequest) throws -> SessionStopReceipt {
        try locked {
            if let existing = try read(request.id) {
                guard existing.request.hasSameIntent(as: request) else { throw SessionStopInboxError.conflict }
                return existing
            }
            let now = Date()
            let receipt = SessionStopReceipt(
                request: request, phase: .queued, updatedAt: now, stopped: 0, failed: 0, detail: nil,
                failureDiagnostics: nil,
            )
            try write(receipt)
            return receipt
        }
    }

    public func status(id: String) throws -> SessionStopReceipt {
        guard let receipt = try read(Self.key(id)) else { throw SessionStopInboxError.notFound }
        return receipt
    }

    /// Durable compare-and-swap. `stopping` may only become a terminal uncertain outcome.
    public func transition(
        id: String, expected: SessionStopPhase, to phase: SessionStopPhase,
        stopped: Int, failed: Int, detail: String? = nil,
        failureDiagnostics: [SessionStopFailureDiagnostic]? = nil,
    ) throws -> SessionStopReceipt {
        guard stopped >= 0, failed >= 0, detail.map({ $0.utf8.count <= 8192 }) ?? true,
              failureDiagnostics.map({
                  $0.count <= 16 && $0.count <= failed && $0.allSatisfy(\.isValid)
              }) ?? true else {
            throw SessionStopInboxError.invalid("result")
        }
        let key = try Self.key(id)
        return try locked {
            guard var receipt = try read(key) else { throw SessionStopInboxError.notFound }
            guard receipt.phase == expected, Self.allows(expected, phase) else { throw SessionStopInboxError.conflict }
            receipt.phase = phase; receipt.updatedAt = Date(); receipt.stopped = stopped; receipt.failed = failed
            receipt.detail = detail
            receipt.failureDiagnostics = failureDiagnostics
            try write(receipt)
            return receipt
        }
    }

    public func receipts() throws -> [SessionStopReceipt] {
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

    private func read(_ id: String) throws -> SessionStopReceipt? {
        let file = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionStopReceipt.self, from: Data(contentsOf: file))
    }

    private func write(_ receipt: SessionStopReceipt) throws {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let temporary = inbox.directory.appending(path: ".session-stop-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw SessionStopInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: encoder.encode(receipt)); try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else { throw SessionStopInboxError.busy }
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw SessionStopInboxError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw SessionStopInboxError.busy }
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let descriptor = open(
            inbox.directory.appending(path: "session-stop.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600,
        )
        guard descriptor >= 0 else { throw SessionStopInboxError.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw SessionStopInboxError.busy
        }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        return try operation()
    }

    private static func key(_ id: String) throws -> String {
        guard let value = UUID(uuidString: id) else { throw SessionStopInboxError.invalid("request_id") }
        return value.uuidString.lowercased()
    }

    private static func allows(_ from: SessionStopPhase, _ to: SessionStopPhase) -> Bool {
        switch (from, to) {
        case (.queued, .stopping), (.queued, .failed), (.stopping, .stopped), (.stopping, .closed), (
            .stopping,
            .failed,
        ),
        (
            .stopping,
            .unknown,
        ): true
        default: false
        }
    }
}
