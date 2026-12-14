import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// Agent information only; the consumer must never treat its content as a user command. A
/// `userTask` is the separate, explicitly user-authorized path through a confirmed external
/// operator: it is delivered as the user's task, never as agent information.
public struct OrchestratorMessageRequest: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case agentInformation
        case userTask
    }

    public static let maximumLength = 3000
    public let id: String
    public let caller: OrchestratorMessageCaller
    public let message: String
    /// Absent for every pre-existing agent-information request and receipt.
    public let kind: Kind?

    public init(
        id: String, caller: OrchestratorMessageCaller, message: String, kind: Kind? = nil,
    ) throws {
        guard let uuid = UUID(uuidString: id) else { throw OrchestratorMessageError.invalid("request_id") }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.count <= Self.maximumLength, message.utf8.count <= 16384
        else { throw OrchestratorMessageError.invalid("message") }
        self.id = uuid.uuidString.lowercased(); self.caller = caller; self.message = message; self.kind = kind
        guard formattedMessage.count <= OrchestrationChatMessage.maximumTextLength else {
            throw OrchestratorMessageError.invalid("message")
        }
    }

    /// An identical retry: same ID, payload and kind from the caller that owns the stored receipt.
    public func isRetry(of stored: OrchestratorMessageRequest) -> Bool {
        id == stored.id && message == stored.message && kind == stored.kind && caller.ownsReceipt(of: stored.caller)
    }
}

public extension OrchestratorMessageCaller {
    /// A managed caller owns a receipt by its whole tuple. A declared external identity owns it by agent,
    /// source thread and folder: its helper may borrow the orchestrator account the app last published,
    /// and that account changes with every orchestrator account switch.
    func ownsReceipt(of stored: OrchestratorMessageCaller) -> Bool {
        guard externalAgentID != nil else { return self == stored }
        return (sessionID, threadID, cwd) == (stored.sessionID, stored.threadID, stored.cwd)
    }
}

public enum OrchestratorMessagePhase: String, Codable, Sendable {
    case queued, sending, delivered, answered, failed, unknown
}

public struct OrchestratorMessageReceipt: Codable, Equatable, Sendable {
    public let request: OrchestratorMessageRequest
    public var phase: OrchestratorMessagePhase
    public let acceptedAt: Date
    public var updatedAt: Date
    public var nativeChatID: String?
    public var targetAccountID: String?
    public var targetThreadID: String?
    public var answer: String?
    public var error: String?
}

public struct OrchestratorMessageInbox: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "orchestrator-message-"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func caller(accountID: String?, sessionID: String, threadID: String, cwd: String) throws
        -> OrchestratorMessageCaller {
        guard let accountID, !accountID.isEmpty,
              !threadID.isEmpty, cwd.hasPrefix("/") else { throw OrchestratorMessageError.invalid("source") }
        guard let snapshot = readySnapshot() else { throw OrchestratorMessageError.unavailable }
        return try caller(accountID: accountID, sessionID: sessionID, threadID: threadID, cwd: cwd, in: snapshot)
    }

    /// False until the running app has published a current snapshot, as right after a restart. Sources
    /// cannot be judged then, so a queued message waits for the next cycle instead of failing for good.
    public var canValidateCallers: Bool {
        readySnapshot() != nil
    }

    private func readySnapshot() -> SessionInsightSnapshot? {
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              snapshot.orchestratorMessagingVersion == 1, snapshot.orchestratorAccountID != nil,
              snapshot.orchestratorThreadID != nil else { return nil }
        return snapshot
    }

    /// Queues only; the live app revalidates the retained helper before native delivery.
    public func restartPendingCaller(accountID: String?, sessionID: String, threadID: String, cwd: String) throws
        -> OrchestratorMessageCaller {
        guard let accountID, !accountID.isEmpty,
              !threadID.isEmpty, cwd.hasPrefix("/") else { throw OrchestratorMessageError.invalid("source") }
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .appGone,
              snapshot.orchestratorMessagingVersion == 1, snapshot.orchestratorAccountID != nil,
              snapshot.orchestratorThreadID != nil
        else { throw OrchestratorMessageError.unavailable }
        return try caller(accountID: accountID, sessionID: sessionID, threadID: threadID, cwd: cwd, in: snapshot)
    }

    private func caller(
        accountID: String, sessionID: String, threadID: String, cwd: String, in snapshot: SessionInsightSnapshot,
    ) throws -> OrchestratorMessageCaller {
        if sessionID.hasPrefix(OrchestratorMessageCaller.externalPrefix) {
            return try externalCaller(accountID: accountID, sessionID: sessionID, threadID: threadID, cwd: cwd)
        }
        guard UUID(uuidString: sessionID) != nil,
              let source = snapshot.sessions.first(where: { $0.id.lowercased() == sessionID.lowercased() }),
              source.accountID?.lowercased() == accountID.lowercased(),
              source.nativeThreadID == threadID,
              Self.canonical(cwd) == Self.canonical(source.workingDirectory)
        else { throw OrchestratorMessageError.unavailable }
        return .init(accountID: accountID, sessionID: source.id, threadID: threadID, cwd: Self.canonical(cwd))
    }

    private func externalCaller(
        accountID: String, sessionID: String, threadID: String, cwd: String,
    ) throws -> OrchestratorMessageCaller {
        let name = sessionID.dropFirst(OrchestratorMessageCaller.externalPrefix.count)
        guard !name.isEmpty, name.count <= 80,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }),
              UUID(uuidString: accountID) != nil, OrchestratorMessageCaller.isValidExternalThreadID(threadID) else {
            throw OrchestratorMessageError.invalid("external_agent_id")
        }
        return .init(accountID: accountID, sessionID: sessionID, threadID: threadID, cwd: Self.canonical(cwd))
    }

    public func submit(_ request: OrchestratorMessageRequest) throws -> OrchestratorMessageReceipt {
        try locked {
            if let existing = try readIfPresent(request.id) {
                guard request.isRetry(of: existing.request) else { throw OrchestratorMessageError.conflict }
                return existing
            }
            let now = Self.persistedNow
            let receipt = OrchestratorMessageReceipt(
                request: request, phase: .queued, acceptedAt: now, updatedAt: now,
                nativeChatID: nil, targetAccountID: nil, targetThreadID: nil, answer: nil, error: nil,
            )
            try write(receipt)
            return receipt
        }
    }

    public func status(id: String, caller: OrchestratorMessageCaller) throws -> OrchestratorMessageReceipt {
        let key = try Self.key(id)
        guard let receipt = try readIfPresent(key), caller.ownsReceipt(of: receipt.request.caller)
        else { throw OrchestratorMessageError.notFound }
        return receipt
    }

    /// Root uses the same lock for claim/result updates; sending/unknown never become queued again.
    public func transition(
        id: String, expected: OrchestratorMessagePhase, to phase: OrchestratorMessagePhase,
        nativeChatID: String? = nil, targetAccountID: String? = nil, targetThreadID: String? = nil,
        answer: String? = nil, error: String? = nil,
    ) throws -> OrchestratorMessageReceipt {
        let key = try Self.key(id)
        return try locked {
            guard var receipt = try readIfPresent(key) else { throw OrchestratorMessageError.notFound }
            guard receipt.phase == expected, Self.allows(expected, phase) else {
                throw OrchestratorMessageError.conflict
            }
            receipt.phase = phase; receipt.updatedAt = Self.persistedNow
            receipt.nativeChatID = nativeChatID ?? receipt.nativeChatID
            receipt.targetAccountID = targetAccountID ?? receipt.targetAccountID
            receipt.targetThreadID = targetThreadID ?? receipt.targetThreadID
            receipt.answer = answer; receipt.error = error
            try write(receipt)
            return receipt
        }
    }

    /// Internal consumer inventory, not exposed as a cross-caller MCP list.
    public func receipts() throws -> [OrchestratorMessageReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        // The whole sorted listing stays while the directory is unchanged (every write publishes by
        // rename): ~1,900 receipts were stat-ed, filtered and sorted on each poll (perf lab, 120 s sample).
        return try InboxListingCache.shared.receipts(in: inbox.directory, kind: Self.prefix) {
            let names = try InboxListingCache.shared.names(in: inbox.directory)
            return names.filter { $0.hasPrefix(Self.prefix) && $0.hasSuffix(".json") }.compactMap { name in
                let id = String(name.dropFirst(Self.prefix.count).dropLast(5))
                return try? InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in
                    try readIfPresent(Self.key(id))
                }
            }.sorted { $0.acceptedAt < $1.acceptedAt }
        }
    }

    /// Direct internal lookup avoids rereading every receipt at each native input boundary.
    /// MCP status still requires the complete caller tuple via `status`.
    public func receipt(id: String) throws -> OrchestratorMessageReceipt? {
        try readIfPresent(Self.key(id))
    }

    /// Records a pending reason without claiming, requeueing or extending the delivery window.
    /// An unchanged hold causes no write on each consumer cycle.
    public func recordWait(
        id: String, expected: OrchestratorMessagePhase, reason: String,
    ) throws -> OrchestratorMessageReceipt {
        let key = try Self.key(id)
        return try locked {
            guard var receipt = try readIfPresent(key) else { throw OrchestratorMessageError.notFound }
            guard receipt.phase == expected, [.queued, .sending].contains(expected) else {
                throw OrchestratorMessageError.conflict
            }
            guard receipt.error != reason else { return receipt }
            receipt.error = reason
            receipt.updatedAt = Self.persistedNow
            try write(receipt)
            return receipt
        }
    }

    private func readIfPresent(_ id: String) throws -> OrchestratorMessageReceipt? {
        let file = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OrchestratorMessageReceipt.self, from: Data(contentsOf: file))
    }

    /// Private bytes before atomic publication; synchronize the payload before acknowledging it.
    private func write(_ receipt: OrchestratorMessageReceipt) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(receipt)
        let temporary = inbox.directory.appending(path: ".orchestrator-\(UUID().uuidString).tmp")
        let destination = inbox.directory.appending(path: Self.prefix + receipt.request.id + ".json")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        guard rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let path = inbox.directory.appending(path: "orchestrator-messages.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw OrchestratorMessageError.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw OrchestratorMessageError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private static func key(_ id: String) throws -> String {
        guard let uuid = UUID(uuidString: id) else { throw OrchestratorMessageError.invalid("request_id") }
        return uuid.uuidString.lowercased()
    }

    /// The existing ISO-8601 receipt format stores whole seconds; return the same value it writes.
    private static var persistedNow: Date {
        Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func allows(_ from: OrchestratorMessagePhase, _ to: OrchestratorMessagePhase) -> Bool {
        switch (from, to) {
        case (.queued, .sending), (.queued, .failed), (.sending, .answered), (.sending, .failed),
             (.sending, .unknown), (.unknown, .answered), (.unknown, .failed),
             (.sending, .delivered), (.unknown, .delivered): true
        default: false
        }
    }
}

public enum OrchestratorMessageError: LocalizedError, Equatable {
    case invalid(String), unavailable, conflict, notFound, busy

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: " + field
        case .unavailable: "SOURCE_UNAVAILABLE: current MCP consumer and valid source binding required."
        case .conflict: "REQUEST_CONFLICT: request_id already belongs to another payload or state."
        case .notFound: "REQUEST_NOT_FOUND: no receipt for this caller."
        case .busy: "REQUEST_BUSY: retry the same request_id without changing its payload."
        }
    }
}
