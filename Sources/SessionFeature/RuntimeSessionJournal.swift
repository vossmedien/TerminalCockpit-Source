import CoreDomain
import Foundation

/// A native conversation is one segment of the existing logical Cockpit session.
public struct RuntimeSessionSegment: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let sessionID: SessionID
    public let target: SessionRuntimeTarget
    public let historyAccountID: AccountID
    public let threadID: String
    public let workingDirectory: String
    public let startedAt: Date

    public init(
        id: UUID = UUID(), sessionID: SessionID, target: SessionRuntimeTarget,
        historyAccountID: AccountID, threadID: String, workingDirectory: String, startedAt: Date = Date(),
    ) {
        self.id = id
        self.sessionID = sessionID
        self.target = target
        self.historyAccountID = historyAccountID
        self.threadID = threadID
        self.workingDirectory = workingDirectory
        self.startedAt = startedAt
    }

    /// Login accounts can change while the native history and its item identities remain the same.
    public var transcriptKey: String {
        [target.provider.rawValue, historyAccountID.rawValue.uuidString, threadID].joined(separator: "/")
    }
}

public struct RuntimeJournalEntry: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case user, assistant, plan
    }

    public let nativeID: String
    public let turnID: String?
    public let kind: Kind
    public let text: String
    public let nativeDate: Date?
    public let endsTurn: Bool

    public init(
        nativeID: String, turnID: String? = nil, kind: Kind, text: String,
        nativeDate: Date? = nil, endsTurn: Bool = false,
    ) {
        self.nativeID = nativeID
        self.turnID = turnID
        self.kind = kind
        self.text = text
        self.nativeDate = nativeDate
        self.endsTurn = endsTurn
    }
}

/// A cursor is source-specific observation data, never a grant to resume a runtime.
public struct RuntimeJournalCursor: Codable, Equatable, Sendable {
    public let revision: String
    public let next: String?
    public let complete: Bool
    public let gap: String?

    public init(revision: String, next: String? = nil, complete: Bool, gap: String? = nil) {
        self.revision = revision
        self.next = next
        self.complete = complete
        self.gap = gap
    }
}

public struct RuntimeJournalObservation: Sendable {
    public let segment: RuntimeSessionSegment
    public let entries: [RuntimeJournalEntry]
    public let cursor: RuntimeJournalCursor

    public init(segment: RuntimeSessionSegment, entries: [RuntimeJournalEntry], cursor: RuntimeJournalCursor) {
        self.segment = segment
        self.entries = entries
        self.cursor = cursor
    }
}

/// Each line is independently recoverable. The cursor follows its entries in the durable log.
public struct RuntimeJournalRecord: Codable, Equatable, Sendable {
    public let sequence: UInt64
    public let segment: RuntimeSessionSegment
    public let entry: RuntimeJournalEntry?
    public let cursor: RuntimeJournalCursor?

    public init(
        sequence: UInt64, segment: RuntimeSessionSegment,
        entry: RuntimeJournalEntry? = nil, cursor: RuntimeJournalCursor? = nil,
    ) {
        self.sequence = sequence
        self.segment = segment
        self.entry = entry
        self.cursor = cursor
    }

    public var entryKey: String? {
        entry.map { segment.transcriptKey + "/" + $0.nativeID }
    }
}

public struct RuntimeJournalSnapshot: Sendable {
    public let sessionID: SessionID
    /// Entry records and the newest cursor record of each segment, in log order. A superseded
    /// cursor record stays only in the durable log: a running session appends one per changed
    /// native revision, tens of thousands per day, each holding its own segment (TC#89). The
    /// sequences therefore have gaps: rebuild a snapshot from the durable log, not from `records`.
    public private(set) var records: [RuntimeJournalRecord] = []
    private var segmentBindings: [UUID: RuntimeSessionSegment] = [:]
    private var segmentOrder: [UUID] = []
    private var entryPositions: [String: Int] = [:]
    private var retainedEntries: [RuntimeJournalRecord] = []
    private var cursors: [String: RuntimeJournalCursor] = [:]
    /// Sequence of each segment's newest cursor record; older ones are dropped from `records`.
    private var newestCursorSequence: [UUID: UInt64] = [:]
    private var supersededCursorRecords = 0

    public init(sessionID: SessionID, records: [RuntimeJournalRecord] = []) throws {
        self.sessionID = sessionID
        for record in records {
            try apply(record)
        }
    }

    public var sequence: UInt64 {
        records.last?.sequence ?? 0
    }

    public var segments: [RuntimeSessionSegment] {
        segmentOrder.compactMap { segmentBindings[$0] }
    }

    /// Updates preserve native identity and the original chronological position, including equal texts.
    public var entries: [RuntimeJournalRecord] {
        retainedEntries
    }

    public func cursor(for segment: RuntimeSessionSegment) -> RuntimeJournalCursor? {
        cursors[segment.transcriptKey]
    }

    public func contains(nativeID: String, in segment: RuntimeSessionSegment) -> Bool {
        entryPositions[segment.transcriptKey + "/" + nativeID] != nil
    }

    public func additions(for observation: RuntimeJournalObservation) throws -> [RuntimeJournalRecord] {
        guard observation.segment.sessionID == sessionID else { throw RuntimeJournalError.bindingChanged }
        if let original = segmentBindings[observation.segment.id], original != observation.segment {
            throw RuntimeJournalError.bindingChanged
        }
        var known: [String: RuntimeJournalEntry] = [:]
        var pending: [RuntimeJournalRecord] = []
        for entry in observation.entries {
            guard !entry.nativeID.isEmpty else { throw RuntimeJournalError.missingNativeIdentity }
            let key = observation.segment.transcriptKey + "/" + entry.nativeID
            let original = known[key] ?? entryPositions[key].flatMap { retainedEntries[$0].entry }
            if let original, original.kind != entry.kind {
                throw RuntimeJournalError.invalidLog
            }
            guard original != entry else { continue }
            pending.append(.init(
                sequence: sequence + UInt64(pending.count) + 1,
                segment: observation.segment,
                entry: entry,
            ))
            known[key] = entry
        }
        if cursor(for: observation.segment) != observation.cursor
            || segmentBindings[observation.segment.id] == nil {
            pending.append(.init(
                sequence: sequence + UInt64(pending.count) + 1,
                segment: observation.segment,
                cursor: observation.cursor,
            ))
        }
        return pending
    }

    public mutating func apply(_ record: RuntimeJournalRecord) throws {
        guard record.segment.sessionID == sessionID, record.sequence == sequence + 1,
              (record.entry == nil) != (record.cursor == nil) else { throw RuntimeJournalError.invalidLog }
        if let entry = record.entry, entry.nativeID.isEmpty {
            throw RuntimeJournalError.missingNativeIdentity
        }
        if let original = segmentBindings[record.segment.id], original != record.segment {
            throw RuntimeJournalError.bindingChanged
        }
        if let key = record.entryKey, let position = entryPositions[key],
           retainedEntries[position].entry?.kind != record.entry?.kind {
            throw RuntimeJournalError.invalidLog
        }
        if segmentBindings[record.segment.id] == nil {
            segmentOrder.append(record.segment.id)
            segmentBindings[record.segment.id] = record.segment
        }
        // An equal segment shares the first binding's strings instead of each decoded line's copy.
        let stored = RuntimeJournalRecord(
            sequence: record.sequence, segment: segmentBindings[record.segment.id] ?? record.segment,
            entry: record.entry, cursor: record.cursor,
        )
        if let key = stored.entryKey {
            if let position = entryPositions[key] {
                retainedEntries[position] = stored
            } else {
                entryPositions[key] = retainedEntries.count; retainedEntries.append(stored)
            }
        }
        if let cursor = stored.cursor {
            cursors[stored.segment.transcriptKey] = cursor
            if newestCursorSequence.updateValue(stored.sequence, forKey: stored.segment.id) != nil {
                supersededCursorRecords += 1
            }
        }
        records.append(stored)
        dropSupersededCursorRecords()
    }

    /// Amortized: compacts once superseded cursor records are at least half of `records`.
    private mutating func dropSupersededCursorRecords() {
        guard supersededCursorRecords >= 32, supersededCursorRecords * 2 >= records.count else { return }
        records.removeAll { record in
            record.cursor != nil && newestCursorSequence[record.segment.id] != record.sequence
        }
        supersededCursorRecords = 0
    }
}

public protocol RuntimeJournalStoring: Sendable {
    func snapshot(for sessionID: SessionID) async throws -> RuntimeJournalSnapshot
    func append(_ observation: RuntimeJournalObservation) async throws -> RuntimeJournalSnapshot
}

public enum RuntimeJournalError: Error, LocalizedError, Sendable {
    case bindingChanged, missingNativeIdentity, invalidLog, unavailable

    public var errorDescription: String? {
        switch self {
        case .bindingChanged: "Die native Journalquelle gehört nicht mehr zu dieser Session."
        case .missingNativeIdentity: "Der native Verlauf enthält eine Nachricht ohne belegte Identität."
        case .invalidLog: "Das Sessionjournal ist beschädigt; ein Wechsel wurde nicht freigegeben."
        case .unavailable: "Das private Sessionjournal konnte nicht sicher gelesen oder gespeichert werden."
        }
    }
}
