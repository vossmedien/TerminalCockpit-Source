import CoreDomain
import Darwin
import Foundation
import PersistenceAPI

/// An explicit MCP request to rename a project and, optionally, to follow its moved folder.
/// The helper may only admit it; the running Cockpit re-checks authority and performs the change
/// through the same domain path the project sheet uses.
public struct ProjectUpdateRequest: Codable, Equatable, Sendable {
    public let id: String
    public let caller: OrchestratorMessageCaller
    public let projectID: String
    /// Exactly one of both must be present; an empty name is refused, never stored.
    public let name: String?
    public let canonicalPath: String?
    /// TC#309: pause (true) or release (false) the project's board start; nil leaves it.
    public let boardStartPaused: Bool?
    /// TC#309: the project's mandatory board-start rules, verbatim; empty clears them, nil leaves them.
    public let boardStartRules: String?

    public static let maxBoardStartRulesBytes = 4000

    public init(
        id: String, caller: OrchestratorMessageCaller, projectID: String,
        name: String? = nil, canonicalPath: String? = nil,
        boardStartPaused: Bool? = nil, boardStartRules: String? = nil,
    ) throws {
        guard let id = UUID(uuidString: id), let project = UUID(uuidString: projectID) else {
            throw ProjectUpdateError.invalid("project_id")
        }
        try Self.validate(caller: caller)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = trimmedName?.isEmpty == true ? nil : trimmedName
        let normalizedPath = canonicalPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rules = boardStartRules?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedName != nil || normalizedPath != nil || boardStartPaused != nil || rules != nil else {
            throw ProjectUpdateError.invalid("change")
        }
        if let rules, rules.utf8.count > Self.maxBoardStartRulesBytes || rules.contains("\0") {
            throw ProjectUpdateError.invalid("board_start_rules")
        }
        if let normalizedName, normalizedName.utf8.count > 200 || normalizedName.contains(where: \.isNewline) {
            throw ProjectUpdateError.invalid("name")
        }
        if let normalizedPath {
            guard normalizedPath.hasPrefix("/"), !normalizedPath.contains(where: { $0.isNewline || $0 == "\0" }),
                  normalizedPath.utf8.count <= 4096, normalizedPath != "/" else {
                throw ProjectUpdateError.invalid("canonical_path")
            }
        }
        self.id = id.uuidString.lowercased()
        self.caller = caller
        self.projectID = project.uuidString.lowercased()
        self.name = normalizedName
        self.canonicalPath = normalizedPath
        self.boardStartPaused = boardStartPaused
        self.boardStartRules = rules
    }

    /// Whether the request changes the catalog (name or folder); a board-start-only request does not.
    public var changesCatalog: Bool {
        name != nil || canonicalPath != nil
    }

    private static func validate(caller: OrchestratorMessageCaller) throws {
        guard UUID(uuidString: caller.accountID) != nil,
              !caller.threadID.isEmpty, caller.threadID.utf8.count <= 1024,
              caller.cwd.hasPrefix("/"), caller.cwd.utf8.count <= 4096 else {
            throw ProjectUpdateError.invalid("caller")
        }
        if caller.isManaged {
            guard UUID(uuidString: caller.sessionID) != nil else { throw ProjectUpdateError.invalid("caller") }
        } else {
            guard caller.externalAgentID != nil,
                  OrchestratorMessageCaller.isValidExternalThreadID(caller.threadID) else {
                throw ProjectUpdateError.invalid("caller")
            }
        }
    }

    func sameIntent(as other: Self) -> Bool {
        caller == other.caller && projectID == other.projectID && name == other.name
            && canonicalPath == other.canonicalPath && boardStartPaused == other.boardStartPaused
            && boardStartRules == other.boardStartRules
    }
}

public enum ProjectUpdatePhase: String, Codable, Sendable {
    case queued, updating, done, failed, unknown

    /// Only an unfinished request still claims its intent; a finished one frees it again.
    var isOpen: Bool {
        self == .queued || self == .updating
    }
}

public struct ProjectUpdateReceipt: Codable, Equatable, Sendable {
    public let request: ProjectUpdateRequest
    public var phase: ProjectUpdatePhase
    public let acceptedAt: Date
    public var updatedAt: Date
    /// The state after the change; nil while queued and on a failed or unknown request.
    public var name: String?
    public var canonicalPath: String?
    public var rewrittenSessionReferences: Int?
    public var rewrittenWorktrees: Int?
    public var error: String?
}

/// Durable, caller-bound admission for the explicit project-update MCP tool.
public struct ProjectUpdateInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "project-update-"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: ProjectUpdateRequest) throws -> ProjectUpdateReceipt {
        try locked {
            if let existing = try read(request.id) {
                guard existing.request.sameIntent(as: request) else { throw ProjectUpdateError.conflict }
                return existing
            }
            // Only an open intent blocks a second request ID: X→A, later X→B, later X→A again must
            // stay possible. Idempotency itself is per request ID (above).
            guard try !(receipts().contains {
                $0.request.sameIntent(as: request) && $0.phase.isOpen
            }) else {
                throw ProjectUpdateError.conflict
            }
            let now = Self.persistedNow
            let receipt = ProjectUpdateReceipt(
                request: request, phase: .queued, acceptedAt: now, updatedAt: now,
                name: nil, canonicalPath: nil, rewrittenSessionReferences: nil, rewrittenWorktrees: nil, error: nil,
            )
            try writeNew(receipt)
            return receipt
        }
    }

    public func status(id: String, caller: OrchestratorMessageCaller) throws -> ProjectUpdateReceipt {
        guard let receipt = try read(key(id)), receipt.request.caller == caller else {
            throw ProjectUpdateError.notFound
        }
        return receipt
    }

    public func receipts() throws -> [ProjectUpdateReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            let id = String(name.dropFirst(Self.prefix.count).dropLast(5))
            return try InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in try read(id) }
        }.sorted { $0.acceptedAt < $1.acceptedAt }
    }

    public func transition(
        _ receipt: ProjectUpdateReceipt, to phase: ProjectUpdatePhase,
        name: String? = nil, canonicalPath: String? = nil, rewrittenSessionReferences: Int? = nil,
        rewrittenWorktrees: Int? = nil, error: String? = nil,
    ) throws -> ProjectUpdateReceipt {
        try locked {
            guard var current = try read(receipt.request.id), current == receipt else {
                throw ProjectUpdateError.conflict
            }
            guard Self.allowed(current.phase, phase) else { throw ProjectUpdateError.conflict }
            current.phase = phase
            current.updatedAt = Self.persistedNow
            current.name = name ?? current.name
            current.canonicalPath = canonicalPath ?? current.canonicalPath
            current.rewrittenSessionReferences = rewrittenSessionReferences ?? current.rewrittenSessionReferences
            current.rewrittenWorktrees = rewrittenWorktrees ?? current.rewrittenWorktrees
            current.error = error
            try overwrite(current)
            return current
        }
    }

    private func read(_ id: String) throws -> ProjectUpdateReceipt? {
        let url = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ProjectUpdateReceipt.self, from: Data(contentsOf: url))
    }

    private func writeNew(_ receipt: ProjectUpdateReceipt) throws {
        try FileManager.default.createDirectory(
            at: inbox.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        let url = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ProjectUpdateError.conflict }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes(receipt)); try handle.synchronize()
    }

    private func overwrite(_ receipt: ProjectUpdateReceipt) throws {
        let file = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        try bytes(receipt).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func bytes(_ receipt: ProjectUpdateReceipt) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(receipt)
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let lock = inbox.directory.appending(path: "project-update.lock").path
        let descriptor = open(lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ProjectUpdateError.unavailable }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw ProjectUpdateError.unavailable }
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

    private static func allowed(_ from: ProjectUpdatePhase, _ to: ProjectUpdatePhase) -> Bool {
        switch (from, to) {
        case (.queued, .updating), (.queued, .failed), (.updating, .done), (.updating, .failed),
             (.updating, .unknown): true
        default: false
        }
    }
}

public enum ProjectUpdateError: LocalizedError, Equatable {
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
