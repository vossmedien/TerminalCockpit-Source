import Darwin
import Foundation

/// How the launch hold is released, named like the three UI actions (AC-S5).
public enum LaunchHoldMode: String, Codable, Sendable, CaseIterable {
    /// "Alles fortsetzen".
    case all
    /// "Wartende Arbeit fortsetzen" after "Sicher öffnen".
    case heldWork = "held_work"
    /// "Sicher öffnen".
    case safe
}

public enum LaunchHoldState: String, Codable, Sendable {
    case heldAwaitingDecision = "held_awaiting_decision"
    case heldSafe = "held_safe"
    case released
}

/// What the app last wrote about the hold (`launch-hold.json`). Counts exist while work is held.
public struct LaunchHoldStatus: Codable, Equatable, Sendable {
    public var state: LaunchHoldState
    public var rememberedSessions: Int?
    public var approvedStarts: Int?
    public var delegationRequests: Int?
    public var coordinatorWasRunning: Bool?
    public var updatedAt: Date

    public init(
        state: LaunchHoldState, rememberedSessions: Int? = nil, approvedStarts: Int? = nil,
        delegationRequests: Int? = nil, coordinatorWasRunning: Bool? = nil, updatedAt: Date = Date(),
    ) {
        self.state = state
        self.rememberedSessions = rememberedSessions
        self.approvedStarts = approvedStarts
        self.delegationRequests = delegationRequests
        self.coordinatorWasRunning = coordinatorWasRunning
        self.updatedAt = updatedAt
    }

    func sameContent(as other: Self) -> Bool {
        var copy = other
        copy.updatedAt = updatedAt
        return copy == self
    }
}

/// A durable release request from an external operator (setting plus token; the app re-checks the
/// setting before it acts) or from the logged-in local operator's CLI (`launch-hold`), like `session-stop`.
public struct LaunchHoldRequest: Codable, Equatable, Sendable, Identifiable {
    /// Reserved for the local CLI; the MCP tool refuses it as an external identity.
    public static let localOperatorID = "local-operator"

    public let id: String
    public let mode: LaunchHoldMode
    public let agentId: String
    public let createdAt: Date
    /// Where the request came from (`ControlOrigin`), always named; old files without it: `.legacy`, ORIGIN_MISSING.
    public let origin: ControlOrigin

    public init(
        id: String, mode: LaunchHoldMode, agentID: String, createdAt: Date = Date(), origin: ControlOrigin,
    ) throws {
        guard let uuid = UUID(uuidString: id), !agentID.isEmpty, agentID.utf8.count <= 80 else {
            throw LaunchHoldInboxError.invalid("request")
        }
        self.id = uuid.uuidString.lowercased()
        self.mode = mode
        agentId = agentID
        self.createdAt = createdAt
        self.origin = origin
    }

    /// Only the self-declared agent name; the app decides by `origin` (`CockpitControlGate`), not by this.
    public var isLocalOperator: Bool {
        agentId == Self.localOperatorID
    }

    /// Creation time is deliberately not an idempotency input.
    public func hasSameIntent(as other: Self) -> Bool {
        id == other.id && mode == other.mode && agentId == other.agentId && origin == other.origin
    }
}

public enum LaunchHoldPhase: String, Codable, Sendable {
    case queued, applied, rejected
}

public struct LaunchHoldReceipt: Codable, Equatable, Sendable {
    public let request: LaunchHoldRequest
    public var phase: LaunchHoldPhase
    public var updatedAt: Date
    /// Why a request was rejected: `not_held`, `wrong_state`, `earlier_launch`, `external_control_off`.
    public var reason: String?
}

public enum LaunchHoldInboxError: LocalizedError, Equatable {
    case invalid(String), conflict, notFound, busy

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: \(field)"
        case .conflict: "REQUEST_CONFLICT: request_id belongs to another launch-hold intent or state."
        case .notFound: "REQUEST_NOT_FOUND: no launch-hold receipt exists."
        case .busy: "REQUEST_BUSY: retry the same request_id."
        }
    }
}

/// Request/receipt store plus the status file. A request is resolved by one compare-and-swap, so
/// the app consumes it once; a repeated `request_id` returns the stored receipt.
/// Ceiling: finished receipts are not archived (a launch has a handful of requests at most).
public struct LaunchHoldInbox: Sendable {
    /// The delegation receipts of the same folder.
    public let inbox: DelegationInbox
    private static let prefix = "launch-hold-"
    private static let statusName = "launch-hold.json"
    /// Not under `prefix`: `pending` reads every `launch-hold-*.json` as a release request.
    private static let plannedEndName = "planned-restart.json"
    private static let launchRecordName = "previous-launch.json"

    public init(inbox: DelegationInbox) {
        self.inbox = inbox
    }

    public func submit(_ request: LaunchHoldRequest) throws -> LaunchHoldReceipt {
        try locked {
            if let existing = try read(request.id) {
                guard existing.request.hasSameIntent(as: request) else { throw LaunchHoldInboxError.conflict }
                return existing
            }
            let receipt = LaunchHoldReceipt(request: request, phase: .queued, updatedAt: Date(), reason: nil)
            try write(receipt)
            return receipt
        }
    }

    public func receipt(id: String) throws -> LaunchHoldReceipt {
        guard let receipt = try read(Self.key(id)) else { throw LaunchHoldInboxError.notFound }
        return receipt
    }

    public func pending() throws -> [LaunchHoldReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        // An unreadable file is skipped, not thrown. Shared listing revision, decode per replaced file (TC#90).
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json") else { return nil }
            let id = String(name.dropFirst(Self.prefix.count).dropLast(5))
            return try? InboxReceiptCache.shared.value(at: inbox.directory.appending(path: name)) { _ in try read(id) }
        }.filter { $0.phase == .queued }.sorted { $0.request.createdAt < $1.request.createdAt }
    }

    /// Queued becomes applied or rejected exactly once; a second resolve conflicts.
    @discardableResult
    public func resolve(id: String, applied: Bool, reason: String? = nil) throws -> LaunchHoldReceipt {
        let key = try Self.key(id)
        return try locked {
            guard var receipt = try read(key) else { throw LaunchHoldInboxError.notFound }
            guard receipt.phase == .queued else { throw LaunchHoldInboxError.conflict }
            receipt.phase = applied ? .applied : .rejected
            receipt.reason = applied ? nil : reason
            receipt.updatedAt = Date()
            try write(receipt)
            return receipt
        }
    }

    public func readStatus() -> LaunchHoldStatus? {
        let file = inbox.directory.appending(path: Self.statusName)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? Self.decoder.decode(LaunchHoldStatus.self, from: data)
    }

    /// Writes only a changed status, so the file's `updated_at` means "last change".
    public func writeStatus(_ status: LaunchHoldStatus) throws {
        if let current = readStatus(), current.sameContent(as: status) {
            return
        }
        try atomicWrite(Self.encoder.encode(status), to: Self.statusName)
    }

    public static func json(_ value: some Encodable) throws -> Data {
        try encoder.encode(value)
    }

    /// Records this launch and returns the previous one's start. Called once per real launch, before
    /// its first window, whatever the verdict; an unreadable record counts as none (the hold stays).
    public func swapLaunchRecord(_ record: LaunchHoldLaunchRecord) -> LaunchHoldLaunchRecord? {
        let file = inbox.directory.appending(path: Self.launchRecordName)
        let previous = (try? Data(contentsOf: file))
            .flatMap { try? Self.decoder.decode(LaunchHoldLaunchRecord.self, from: $0) }
        do {
            try atomicWrite(Self.encoder.encode(record), to: Self.launchRecordName)
        } catch {
            // Without this launch on record, a crash of this run would be judged against an older one.
            try? FileManager.default.removeItem(at: file)
        }
        return previous
    }

    /// Marks this run's record released, once; a record of another launch is left alone.
    public func markLaunchReleased(launchedAt: Date) {
        let file = inbox.directory.appending(path: Self.launchRecordName)
        guard let data = try? Data(contentsOf: file),
              var record = try? Self.decoder.decode(LaunchHoldLaunchRecord.self, from: data),
              !record.released, abs(record.launchedAt.timeIntervalSince(launchedAt)) < 1 else { return }
        record.released = true
        try? atomicWrite(Self.encoder.encode(record), to: Self.launchRecordName)
    }

    /// The ending app's mark; a newer end replaces an unread one.
    public func recordPlannedEnd(_ end: LaunchHoldPlannedEnd) throws {
        try atomicWrite(Self.encoder.encode(end), to: Self.plannedEndName)
    }

    /// Reads the mark and removes it, so it decides one launch only. A mark that cannot be removed
    /// counts as none: it must never release a later launch as well.
    public func takePlannedEnd() -> LaunchHoldPlannedEnd? {
        let file = inbox.directory.appending(path: Self.plannedEndName)
        guard let data = try? Data(contentsOf: file) else { return nil }
        guard (try? FileManager.default.removeItem(at: file)) != nil else { return nil }
        return try? Self.decoder.decode(LaunchHoldPlannedEnd.self, from: data)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        // Fractional seconds keep requests of one second in submission order (`pending`).
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Self.dateStyle))
        }
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try Date(decoder.singleValueContainer().decode(String.self), strategy: Self.dateStyle)
        }
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private static let dateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private func read(_ id: String) throws -> LaunchHoldReceipt? {
        let file = inbox.directory.appending(path: Self.prefix + id + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Self.decoder.decode(LaunchHoldReceipt.self, from: Data(contentsOf: file))
    }

    private func write(_ receipt: LaunchHoldReceipt) throws {
        try atomicWrite(Self.encoder.encode(receipt), to: Self.prefix + receipt.request.id + ".json")
    }

    private func atomicWrite(_ data: Data, to name: String) throws {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let temporary = inbox.directory.appending(path: ".launch-hold-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw LaunchHoldInboxError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(temporary.path, inbox.directory.appending(path: name).path) == 0 else {
            throw LaunchHoldInboxError.busy
        }
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let descriptor = open(
            inbox.directory.appending(path: "launch-hold.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600,
        )
        guard descriptor >= 0 else { throw LaunchHoldInboxError.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw LaunchHoldInboxError.busy
        }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        return try operation()
    }

    private static func key(_ id: String) throws -> String {
        guard let value = UUID(uuidString: id) else { throw LaunchHoldInboxError.invalid("request_id") }
        return value.uuidString.lowercased()
    }
}
