import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// An authorized caller's archive or answer for one inbox entry; the app re-checks revision and delivers it.
public struct InboxActionRequest: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case archive, answer, leadDecision }

    public let id, eventID: String
    public let action: Action
    public let text: String?
    /// The revision the caller saw; a changed entry is refused instead of acted on blindly.
    public let eventRevision: Int
    /// `external:<agent>` or `session:<tile id>`; a tile may act only on its own entries.
    public let caller: String
    public let createdAt: Date
    /// Only for `leadDecision`; missing in requests written before.
    public let leadDecision: InboxLeadDecision?
    /// The `Q<n>` the caller named instead of `eventID` (TC#226); nil when named by event ID.
    public let shortID: String?

    public init(
        id: String, eventID: String, action: Action, text: String?, eventRevision: Int, caller: String,
        createdAt: Date = Date(), leadDecision: InboxLeadDecision? = nil, shortID: String? = nil,
    ) throws {
        let answered = !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let uuid = UUID(uuidString: id), !eventID.isEmpty, eventID.utf8.count <= 1000, eventRevision >= 0,
              action != .answer || answered, (action == .leadDecision) == (leadDecision != nil),
              (text ?? "").utf8.count <= 16000 else {
            throw InboxDecisionDeskError.invalid
        }
        (self.id, self.eventID, self.action, self.text) = (
            uuid.uuidString.lowercased(), eventID, action, action == .answer ? text : nil,
        )
        (self.eventRevision, self.caller, self.createdAt) = (eventRevision, caller, createdAt)
        (self.leadDecision, self.shortID) = (leadDecision, shortID)
    }

    func hasSameIntent(as other: Self) -> Bool {
        id == other.id && eventID == other.eventID && action == other.action && text == other.text
            && eventRevision == other.eventRevision && caller == other.caller && leadDecision == other.leadDecision
    }
}

public struct InboxActionReceipt: Codable, Equatable, Sendable {
    /// `unknown`: the app claimed it and began the effect; no outcome was recorded (e.g. it exited).
    public enum Phase: String, Codable, Sendable { case queued, done, failed, unknown }

    public let request: InboxActionRequest; public var phase: Phase
    public var detail: String?; public var updatedAt: Date
    /// An answer between attempts (`InboxAnswerDelivery`); nil for every other receipt and older writers.
    public var delivery: InboxAnswerDelivery?; public var sequence: Int? // TC#259: rising entry number in desk
}

public enum InboxDecisionDeskError: LocalizedError, Equatable {
    case invalid, conflict, notFound

    public var errorDescription: String? {
        switch self {
        case .invalid: "INVALID_ARGUMENT: request_id, event_id, event_revision oder text ungültig."
        case .conflict: "REQUEST_CONFLICT: request_id gehört zu einer anderen Aktion."
        case .notFound: "REQUEST_NOT_FOUND: keine Quittung."
        }
    }
}

/// Files beside session insight: app publishes decisions, helper queues actions (policy boundary, not sandbox).
public struct InboxDecisionDesk: Sendable {
    public let directory: URL
    public init(directory: URL) {
        self.directory = directory
    }

    public init(inbox: DelegationInbox) {
        directory = inbox.directory.deletingLastPathComponent().appending(path: "Inbox Decisions")
    }

    public func publish(_ snapshot: InboxDecisionSnapshot) throws {
        var stamped = snapshot
        stamped.shortIDNext = InboxShortNumbers.floor(
            ledger: shortNumbers(), published: [snapshot, self.snapshot()].compactMap(\.self),
        )
        try write(stamped, to: "decisions.json")
    }

    public func snapshot() -> InboxDecisionSnapshot? {
        try? read(InboxDecisionSnapshot.self, from: "decisions.json")
    }

    /// The same request ID returns its receipt again; another intent under it is a conflict.
    public func submit(_ request: InboxActionRequest) throws -> InboxActionReceipt {
        let name = Self.fileName(request.id)
        if let existing = try? read(InboxActionReceipt.self, from: name) {
            guard existing.request.hasSameIntent(as: request) else { throw InboxDecisionDeskError.conflict }
            return normalized(existing)
        }
        var receipt = InboxActionReceipt(request: request, phase: .queued, detail: nil, updatedAt: Date())
        // A counter that cannot be read or written leaves the number out instead of refusing the request.
        receipt.sequence = try? nextSequence()
        try write(receipt, to: name, exclusive: true)
        return receipt
    }

    /// TC#259: `createdAt` keeps whole seconds, so the order requests entered is this number. It is drawn under
    /// an exclusive lock on the counter file beside the receipts and rises across helper processes; a missing or
    /// unreadable counter resumes above the highest number on disk.
    private func nextSequence() throws -> Int {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: Self.sequenceName).path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        let stored = try handle.readToEnd().flatMap { String(bytes: $0, encoding: .utf8) }.flatMap { Int($0) }
        let next = (stored ?? receipts().compactMap(\.sequence).max() ?? 0) + 1
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(String(next).utf8))
        return next
    }

    public func status(id: String) throws -> InboxActionReceipt {
        guard let uuid = UUID(uuidString: id) else { throw InboxDecisionDeskError.invalid }
        guard let receipt = try? read(InboxActionReceipt.self, from: Self.fileName(uuid.uuidString.lowercased()))
        else { throw InboxDecisionDeskError.notFound }
        return normalized(receipt)
    }

    /// Unclaimed requests only: a claimed one is never carried out again, even when its outcome is missing.
    /// Polled every five seconds: the listing waits for a directory change and each receipt for a
    /// change of its file (load-lab sample of build 1834 at rest: opening every receipt each tick, 23 of
    /// 8,261 samples).
    public func queued() -> [InboxActionReceipt] {
        receipts().filter { $0.phase == .queued && !isClaimed($0.request.id) }
            .sorted { $0.request.createdAt < $1.request.createdAt }
    }

    private func receipts() -> [InboxActionReceipt] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        return names.filter { $0.hasPrefix("action-") && $0.hasSuffix(".json") }.compactMap { name in
            // An unreadable receipt is remembered as nil until its file changes, so it is not decoded every poll.
            let url = directory.appending(path: name)
            let cached: InboxActionReceipt?? = try? InboxReceiptCache.shared.value(at: url) { _ in
                .some(try? read(InboxActionReceipt.self, from: name))
            }
            return cached ?? nil
        }
    }

    /// Answers whose closed question went to their session as a note: claimed, so never run again, and
    /// followed until the note's journal entry settles.
    public func noteTracking() -> [InboxActionReceipt] {
        receipts().filter { $0.phase == .queued && $0.delivery?.state == .note && isClaimed($0.request.id) }
    }

    /// An answer that typed nothing waits again: the receipt says `queued` with its delivery state first,
    /// then the claim goes. An exit in between leaves a claimed `queued` waiting receipt, which
    /// `recoverInterruptedRequeues` releases at the next start; a claim alone (an attempt that was cut
    /// off) stays `unknown` and is never replayed.
    public func requeue(_ receipt: InboxActionReceipt, delivery: InboxAnswerDelivery) throws {
        var next = receipt
        (next.phase, next.delivery) = (.queued, delivery)
        (next.detail, next.updatedAt) = (InboxAnswerPolicy.waitingDetail(delivery), Date())
        try write(next, to: Self.fileName(receipt.request.id))
        try releaseClaim(receipt.request.id)
    }

    /// The note is in the session's journal: the claim stays, the receipt follows the note.
    public func trackNote(_ receipt: InboxActionReceipt, delivery: InboxAnswerDelivery) throws {
        var next = receipt
        (next.phase, next.delivery) = (.queued, delivery)
        (next.detail, next.updatedAt) = (InboxAnswerPolicy.waitingDetail(delivery), Date())
        try write(next, to: Self.fileName(receipt.request.id))
    }

    /// Run once before the first attempt after a start, while nothing else claims: a waiting receipt that
    /// still holds its claim was requeued just before an exit and nothing of it is under way.
    @discardableResult
    public func recoverInterruptedRequeues() -> Int {
        let stranded = receipts()
            .filter { $0.phase == .queued && $0.delivery?.state == .waiting && isClaimed($0.request.id) }
        return stranded.count(where: { (try? releaseClaim($0.request.id)) != nil })
    }

    /// Persists the claim before the effect, like the runtime-control inbox: the exclusive marker
    /// admits one executor, and the receipt reads `unknown` until `finish` records the outcome. False
    /// when another executor already claimed it.
    public func claim(_ receipt: InboxActionReceipt) throws -> Bool {
        do {
            try write(receipt.request.id, to: Self.claimName(receipt.request.id), exclusive: true)
        } catch InboxDecisionDeskError.conflict {
            return false
        }
        var claimed = receipt
        (claimed.phase, claimed.detail, claimed.updatedAt) = (
            .unknown, "Ausführung begonnen; Ergebnis nicht aufgezeichnet.", Date(),
        )
        try write(claimed, to: Self.fileName(receipt.request.id))
        return true
    }

    public func finish(_ receipt: InboxActionReceipt, phase: InboxActionReceipt.Phase, detail: String?) throws {
        var next = receipt
        (next.phase, next.delivery) = (phase, nil)
        (next.detail, next.updatedAt) = (detail.map { String($0.prefix(2000)) }, Date())
        try write(next, to: Self.fileName(receipt.request.id))
    }

    private static let sequenceName = "sequence"
    private static func fileName(_ id: String) -> String {
        "action-\(id).json"
    }

    static func claimName(_ id: String) -> String {
        "claim-\(id).json"
    }

    private func isClaimed(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: Self.claimName(id)).path)
    }

    private func releaseClaim(_ id: String) throws {
        let url = directory.appending(path: Self.claimName(id))
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// A claim whose receipt write was interrupted still reads as `unknown`, never as `queued`. An answer
    /// waiting between attempts or followed as a note says so itself (`delivery`).
    private func normalized(_ receipt: InboxActionReceipt) -> InboxActionReceipt {
        guard receipt.phase == .queued, receipt.delivery == nil, isClaimed(receipt.request.id) else { return receipt }
        var next = receipt
        next.phase = .unknown
        return next
    }

    private func read<Value: Decodable>(_: Value.Type, from name: String) throws -> Value {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Value.self, from: Data(contentsOf: directory.appending(path: name)))
    }

    func write(_ value: some Encodable, to name: String, exclusive: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value), destination = directory.appending(path: name)
        guard exclusive else { return try data.write(to: destination, options: [.atomic]) }
        // A new receipt never replaces one another helper created at the same moment.
        let descriptor = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw InboxDecisionDeskError.conflict }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
    }
}

public extension InboxDecisionDesk {
    /// Submits a batch answer (`Q33 ja, Q35 A, Q39 2`; TC#233): each valid line becomes its own
    /// `InboxActionRequest` with its own receipt via `submit(_:)`; rejected lines never block the rest.
    func submitBatch(
        requestID batchID: String, answers: String, caller: String, createdAt: Date = Date(),
        allows: (InboxDecisionEntry) -> Bool,
    ) throws -> InboxBatchAnswerResult? {
        guard UUID(uuidString: batchID) != nil else { throw InboxDecisionDeskError.invalid }
        guard let snapshot = snapshot() else { return nil }
        let next = shortNumbers()?.next
        let planned = InboxBatchAnswer.plan(answers) {
            InboxBatchAnswer.lookup($0, in: snapshot, next: next, allows: allows)
        }
        guard !planned.isEmpty else { throw InboxDecisionDeskError.invalid }
        return InboxBatchAnswerResult(items: planned.enumerated().map { index, line in
            let lineID = InboxBatchAnswer.lineRequestID(batchRequestID: batchID, index: index, shortID: line.shortID)
            if let existing = try? status(id: lineID) {
                return InboxBatchAnswer.retry(line, existing, caller)
            }
            guard case let .ready(target, answer) = line.outcome else {
                let reason = if case let .rejected(msg) = line.outcome {
                    msg
                } else {
                    "Ungültig."
                }
                return .init(line: line.raw, shortID: line.shortID, status: .rejected, detail: reason)
            }
            do {
                return try .queued(line: line.raw, receipt: submit(InboxActionRequest(
                    id: lineID, eventID: target.eventID, action: .answer, text: answer,
                    eventRevision: target.eventRevision, caller: caller, createdAt: createdAt, shortID: target.shortID,
                )))
            } catch {
                return .init(
                    line: line.raw, shortID: target.shortID, answer: answer, status: .rejected,
                    eventID: target.eventID, detail: error.localizedDescription,
                )
            }
        })
    }
}
