import CoreDomain
import Foundation

/// One durable journal for the existing terminal queue; it never submits or replays input.
struct NativeInstructionStore {
    let connection: SQLiteConnection

    /// The existing 200-outstanding ceiling includes unresolved Goal observations. Older goals
    /// stay recoverable without another ledger; completed observations use ordinary history.
    static let admissionFilter = """
    phase IN ('waiting', 'sending') OR (
        phase IN ('submitted', 'unknown', 'accepted', 'resultSubmitted')
        AND json_extract(receipt_payload, '$.goalRequest') IS NOT NULL
        AND json_extract(receipt_payload, '$.goalObservation') IS NULL
    )
    """

    /// Uncertain inputs do not occupy a dispatch slot, but must never disappear from recovery
    /// or safety fences. Keep their enumeration separate from the unchanged admission ceiling.
    static let recoveryFilter = """
    phase IN ('waiting', 'sending', 'submitted', 'unknown') OR (
        phase IN ('accepted', 'resultSubmitted')
        AND json_extract(receipt_payload, '$.goalRequest') IS NOT NULL
        AND json_extract(receipt_payload, '$.goalObservation') IS NULL
    )
    """

    func record(intentID: String) throws -> NativeInstructionRecord? {
        try NativeInstructionValidation.intentID(intentID)
        let statement = try connection.prepare("""
        SELECT receipt_id, intent_id, phase, queued_at, revision, receipt_payload, body, sender_identifier,
               work_draft_payload
        FROM cockpit_native_instructions WHERE intent_id = ?
        """)
        try statement.bind(intentID, at: 1)
        return try statement.next() ? decode(statement) : nil
    }

    func claim(_ proposed: NativeInstructionRecord) throws -> NativeInstructionRecord {
        try connection.transaction {
            if let existing = try record(intentID: proposed.receipt.intentID) {
                return existing
            }
            try NativeInstructionValidation.newRecord(proposed)
            let count = try connection.prepare("""
            SELECT COUNT(*) FROM cockpit_native_instructions WHERE \(Self.admissionFilter)
            """)
            guard try count.next(), count.integer(at: 0) < NativeInstructionRecord.maximumPending else {
                throw NativeInstructionStoreError.pendingLimit
            }
            try insert(proposed)
            return proposed
        }
    }

    func records(
        limit: Int, pendingOnly: Bool, after: NativeInstructionReceipt? = nil,
    ) throws -> [NativeInstructionRecord] {
        let limit = max(0, min(limit, NativeInstructionRecord.maximumPending))
        guard limit > 0 else { return [] }
        let filter = pendingOnly ? "WHERE (\(Self.recoveryFilter))" : ""
        let cursor = pendingOnly ? after : nil
        let continuation = cursor == nil ? "" : "AND (queued_at, receipt_id) > (?, ?)"
        let direction = pendingOnly ? "ASC" : "DESC"
        let statement = try connection.prepare("""
        SELECT receipt_id, intent_id, phase, queued_at, revision, receipt_payload, body, sender_identifier,
               work_draft_payload
        FROM cockpit_native_instructions \(filter) \(continuation)
        ORDER BY queued_at \(direction), receipt_id \(direction) LIMIT ?
        """)
        if let cursor {
            try statement.bind(cursor.queuedAt.timeIntervalSince1970, at: 1)
            try statement.bind(cursor.receiptID.uuidString, at: 2)
        }
        try statement.bind(limit, at: cursor == nil ? 1 : 3)
        var records: [NativeInstructionRecord] = []
        while try statement.next() {
            try records.append(decode(statement))
        }
        return records
    }

    func transition(_ next: NativeInstructionReceipt, expectedRevision: Int) throws -> Bool {
        try connection.transaction {
            guard let old = try record(intentID: next.intentID), old.receipt.revision == expectedRevision else {
                return false
            }
            try NativeInstructionValidation.receipt(next)
            guard old.permitsReplacement(by: next) else {
                throw NativeInstructionStoreError.invalidTransition
            }
            let statement = try connection.prepare("""
            UPDATE cockpit_native_instructions SET phase = ?, revision = ?, receipt_payload = ?
            WHERE intent_id = ? AND receipt_id = ? AND revision = ?
            """)
            try statement.bind(next.phase.rawValue, at: 1)
            try statement.bind(next.revision, at: 2)
            try statement.bind(AutomationPayload.encode(next), at: 3)
            try statement.bind(next.intentID, at: 4)
            try statement.bind(next.receiptID.uuidString, at: 5)
            try statement.bind(expectedRevision, at: 6)
            try statement.run()
            return true
        }
    }

    /// Account transfer of one unsent lead input: the same intent and conversation, the same lead,
    /// its other account. Refuses a competing revision or any trace of a send.
    func rebindAccount(_ next: NativeInstructionReceipt, expectedRevision: Int) throws -> Bool {
        try connection.transaction {
            guard let old = try record(intentID: next.intentID), old.receipt.revision == expectedRevision else {
                return false
            }
            try NativeInstructionValidation.receipt(next)
            guard old.receipt.permitsAccountRebind(to: next) else {
                throw NativeInstructionStoreError.invalidTransition
            }
            let statement = try connection.prepare("""
            UPDATE cockpit_native_instructions SET revision = ?, receipt_payload = ?
            WHERE intent_id = ? AND receipt_id = ? AND revision = ?
            """)
            try statement.bind(next.revision, at: 1)
            try statement.bind(AutomationPayload.encode(next), at: 2)
            try statement.bind(next.intentID, at: 3)
            try statement.bind(next.receiptID.uuidString, at: 4)
            try statement.bind(expectedRevision, at: 5)
            try statement.run()
            return true
        }
    }

    private func insert(_ record: NativeInstructionRecord) throws {
        let receipt = record.receipt
        let statement = try connection.prepare("""
        INSERT INTO cockpit_native_instructions
            (receipt_id, intent_id, phase, queued_at, revision, receipt_payload, body, sender_identifier,
             work_draft_payload)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        try statement.bind(receipt.receiptID.uuidString, at: 1)
        try statement.bind(receipt.intentID, at: 2)
        try statement.bind(receipt.phase.rawValue, at: 3)
        try statement.bind(receipt.queuedAt.timeIntervalSince1970, at: 4)
        try statement.bind(receipt.revision, at: 5)
        try statement.bind(AutomationPayload.encode(receipt), at: 6)
        try statement.bind(record.text, at: 7)
        try statement.bind(record.senderIdentifier, at: 8)
        try statement.bind(record.workDraft.map { try AutomationPayload.encode($0) }, at: 9)
        try statement.run()
    }

    private func decode(_ statement: SQLiteStatement) throws -> NativeInstructionRecord {
        let receipt = try AutomationPayload.decode(NativeInstructionReceipt.self, statement.text(at: 5))
        try NativeInstructionValidation.receipt(receipt)
        guard receipt.receiptID.uuidString == statement.text(at: 0),
              receipt.intentID == statement.text(at: 1), receipt.phase.rawValue == statement.text(at: 2),
              receipt.queuedAt.timeIntervalSince1970 == statement.double(at: 3),
              receipt.revision == statement.integer(at: 4),
              let text = statement.text(at: 6), let sender = statement.text(at: 7)
        else { throw NativeInstructionStoreError.corruptRecord }
        let draft = try statement.text(at: 8).map {
            try AutomationPayload.decode(NativeInstructionWorkDraft.self, $0)
        }
        let record = NativeInstructionRecord(receipt: receipt, text: text, senderIdentifier: sender, workDraft: draft)
        try NativeInstructionValidation.body(record)
        return record
    }
}
