import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// An explicit MCP request. The helper may admit it, but only the running Cockpit can validate
/// its authority and create or register the folder. A managed tile names the direct user turn;
/// a declared external agent has none and acts on the user's "Externe Agenten dürfen Sessions
/// steuern" setting instead, which the helper and again the app check.
public struct DirectProjectCreateRequest: Codable, Equatable, Sendable {
    public static let maximumLeadTaskLength = OrchestratorMessageRequest.maximumLength
    public let id: String
    public let caller: OrchestratorMessageCaller
    /// The direct user turn; nil exactly for an external agent.
    public let userRequestID: String?
    public let path: String
    public let registerExisting: Bool
    /// The first assignment for the project's lead, started once the project is registered.
    public let leadTask: String?

    public init(
        id: String, caller: OrchestratorMessageCaller, userRequestID: String?, path: String,
        registerExisting: Bool, leadTask: String? = nil,
    ) throws {
        let turn = userRequestID.flatMap(UUID.init(uuidString:))
        let authorized = caller.isManaged ? turn != nil : (userRequestID == nil && caller.externalAgentID != nil)
        guard authorized, let id = UUID(uuidString: id),
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DirectProjectCreateError.invalid("request_id")
        }
        let task = leadTask?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard task.map({ !$0.isEmpty && $0.count <= Self.maximumLeadTaskLength }) != false else {
            throw DirectProjectCreateError.invalid("lead_task")
        }
        self.id = id.uuidString.lowercased()
        self.caller = caller
        self.userRequestID = turn?.uuidString.lowercased()
        self.path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.registerExisting = registerExisting
        self.leadTask = task
    }
}

public enum DirectProjectCreatePhase: String, Codable, Sendable {
    case queued, creating, created, failed, unknown
}

public struct DirectProjectCreateReceipt: Codable, Equatable, Sendable {
    public let request: DirectProjectCreateRequest
    public var phase: DirectProjectCreatePhase
    public let acceptedAt: Date
    public var updatedAt: Date
    public var projectID: String?
    public var canonicalPath: String?
    public var error: String?
    /// What became of `leadTask`'s lead start; missing without one and in receipts written before.
    public var lead: String?
}

/// Durable, caller-bound admission for the explicit project-create MCP tool.
public struct DirectProjectCreateInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "direct-project-create-"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: DirectProjectCreateRequest) throws -> DirectProjectCreateReceipt {
        try locked {
            if let existing = try read(request.id) {
                guard existing.request == request else { throw DirectProjectCreateError.conflict }
                return existing
            }
            if try receipts().contains(where: { $0.request.sameIntent(as: request) }) {
                throw DirectProjectCreateError.conflict
            }
            let now = Self.persistedNow
            let receipt = DirectProjectCreateReceipt(
                request: request, phase: .queued, acceptedAt: now, updatedAt: now,
                projectID: nil, canonicalPath: nil, error: nil,
            )
            try writeNew(receipt)
            return receipt
        }
    }

    public func status(id: String, caller: OrchestratorMessageCaller) throws -> DirectProjectCreateReceipt {
        guard let receipt = try read(key(id)), receipt.request.caller == caller else {
            throw DirectProjectCreateError.notFound
        }
        return receipt
    }

    public func receipts() throws -> [DirectProjectCreateReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            let id = String(name.dropFirst(Self.prefix.count).dropLast(5))
            return try InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in try read(id) }
        }.sorted { $0.acceptedAt < $1.acceptedAt }
    }

    public func transition(
        _ receipt: DirectProjectCreateReceipt, to phase: DirectProjectCreatePhase, projectID: String? = nil,
        canonicalPath: String? = nil, error: String? = nil, lead: String? = nil,
    ) throws -> DirectProjectCreateReceipt {
        try locked {
            guard var current = try read(receipt.request.id), current == receipt else {
                throw DirectProjectCreateError.conflict
            }
            guard allowed(current.phase, phase) else { throw DirectProjectCreateError.conflict }
            current.phase = phase; current.updatedAt = Self.persistedNow
            current.projectID = projectID ?? current.projectID
            current.canonicalPath = canonicalPath ?? current.canonicalPath; current.error = error
            current.lead = lead ?? current.lead
            try overwrite(current)
            return current
        }
    }

    private func read(_ id: String) throws -> DirectProjectCreateReceipt? {
        let url = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DirectProjectCreateReceipt.self, from: Data(contentsOf: url))
    }

    private func writeNew(_ receipt: DirectProjectCreateReceipt) throws {
        try FileManager.default.createDirectory(
            at: inbox.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        let url = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DirectProjectCreateError.conflict }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes(receipt)); try handle.synchronize()
    }

    private func overwrite(_ receipt: DirectProjectCreateReceipt) throws {
        let file = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        try bytes(receipt).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func bytes(_ receipt: DirectProjectCreateReceipt) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(receipt)
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let lock = inbox.directory.appending(path: "direct-project-create.lock").path
        let descriptor = open(lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw DirectProjectCreateError.unavailable }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw DirectProjectCreateError.unavailable }
        defer { flock(descriptor, LOCK_UN) }
        return try action()
    }

    private func key(_ id: String) -> String {
        UUID(uuidString: id)?.uuidString.lowercased() ?? ""
    }

    /// Match the existing ISO-8601 receipt precision before returning an accepted write.
    private static var persistedNow: Date {
        Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    }

    private func allowed(_ from: DirectProjectCreatePhase, _ to: DirectProjectCreatePhase) -> Bool {
        switch (from, to) {
        case (.queued, .creating), (.queued, .failed), (.creating, .created), (.creating, .failed),
             (.creating, .unknown): true
        default: false
        }
    }
}

private extension DirectProjectCreateRequest {
    func sameIntent(as other: DirectProjectCreateRequest) -> Bool {
        caller == other.caller && userRequestID == other.userRequestID && path == other.path
            && registerExisting == other.registerExisting
    }
}

public enum DirectProjectCreateError: LocalizedError, Equatable {
    case invalid(String), unavailable, conflict, notFound
    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: \(field)"
        case .unavailable: "COCKPIT_UNAVAILABLE: running Cockpit validation required."
        case .conflict: "REQUEST_CONFLICT: request_id already belongs to another payload or state."
        case .notFound: "REQUEST_NOT_FOUND: no receipt for this caller."
        }
    }
}
