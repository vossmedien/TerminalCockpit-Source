import CloudKit
import Foundation
import os

extension CloudKitCompanionTransport {
    /// CloudKit throttles record writes separately; reads and other operation types remain available.
    func requireRecordWritesReady(now: Date = Date()) throws {
        let remaining = recordWriteResumeAt.withLock { $0.timeIntervalSince(now) }
        guard remaining <= 0 else {
            throw CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: remaining])
        }
    }

    func recordMutation(now: Date = Date(), _ operation: () async throws -> Void) async throws {
        try requireRecordWritesReady(now: now)
        do {
            try await operation()
        } catch {
            if let delay = (error as? CKError)?.retryAfterSeconds, delay.isFinite, delay > 0 {
                let resumeAt = Date().addingTimeInterval(delay)
                recordWriteResumeAt.withLock { $0 = max($0, resumeAt) }
            }
            throw error
        }
    }

    /// The two CloudKit calls of a save, apart so their order can be tested without a container.
    struct SaveCalls: Sendable {
        let fetch: @Sendable ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
        /// `modifyRecords` with `.ifServerRecordUnchanged`: nothing is written over a version it did not see.
        let modify: @Sendable ([CKRecord]) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
        let validate: @Sendable () throws -> Void
    }

    var saveCalls: SaveCalls {
        SaveCalls(
            fetch: { [self] ids in
                try await withCloudKitDeadline { database in try await database.records(for: ids) }
            },
            modify: { [self] records in
                try await withCloudKitDeadline { database in
                    try await database.modifyRecords(
                        saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false,
                    ).saveResults
                }
            },
            validate: { [self] in try contentProtection?.validateMutation() },
        )
    }

    /// Saves one batch. A record this process saw in iCloud is read first and updated on the read
    /// record (server protection metadata); any other is created without a read, which only ever
    /// answered "Record not found" (51 lines an hour, 10.11.2026). `.ifServerRecordUnchanged` refuses
    /// one that exists after all instead of overwriting it; it is then updated on the server's version
    /// from the refusal, or on a read, unless CloudKit asked to wait. What went up, or proved to be
    /// there, joins `known`, also when the update after a refusal fails.
    static func saveBatch(
        _ batch: [CKRecord], known: OSAllocatedUnfairLock<Set<CKRecord.ID>>, calls: SaveCalls,
    ) async throws {
        let seen = known.withLock { $0 }
        let reread = batch.map(\.recordID).filter { seen.contains($0) }
        try calls.validate()
        let fetched = reread.isEmpty ? [:] : try await calls.fetch(reread)
        try Task.checkCancellation()
        try calls.validate()
        let creating = Set(batch.map(\.recordID)).subtracting(reread)
        var results = try await calls.modify(recordsForSave(batch, fetched: fetched, creating: creating))
        let conflicts = results.compactMap { id, result -> (CKRecord.ID, CKRecord?)? in
            guard case let .failure(error) = result, isConflict(error) else { return nil }
            return (id, (error as? CKError)?.serverRecord)
        }
        note(results, existing: conflicts.map(\.0), in: known)
        if !conflicts.isEmpty, !results.values.contains(where: asksToWait) {
            try await results.merge(resolve(conflicts, in: batch, calls: calls)) { _, retried in retried }
            note(results, existing: [], in: known)
        }
        try throwFirstFailure(results, requested: batch)
    }

    private static func note(
        _ results: [CKRecord.ID: Result<CKRecord, Error>], existing: [CKRecord.ID],
        in known: OSAllocatedUnfairLock<Set<CKRecord.ID>>,
    ) {
        let written = Set(results.compactMap { id, result in (try? result.get()).map { _ in id } })
        known.withLock { $0.formUnion(written.union(existing)) }
    }

    /// CloudKit's load: a second write in the same batch would only meet it again.
    private static func asksToWait(_ result: Result<CKRecord, Error>) -> Bool {
        guard case let .failure(error) = result else { return false }
        return isLoad(error)
    }

    private static func isLoad(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return error.retryAfterSeconds != nil
            || [.zoneBusy, .serviceUnavailable, .requestRateLimited].contains(error.code)
    }

    /// The update on the server's own version: from the refusal, or read when it carried none.
    private static func resolve(
        _ conflicts: [(CKRecord.ID, CKRecord?)], in batch: [CKRecord], calls: SaveCalls,
    ) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        var server: [CKRecord.ID: Result<CKRecord, Error>] = [:]
        for case let (id, record?) in conflicts {
            server[id] = .success(record)
        }
        let unread = conflicts.filter { server[$0.0] == nil }.map(\.0)
        try calls.validate()
        if !unread.isEmpty {
            try await server.merge(calls.fetch(unread)) { first, _ in first }
        }
        try Task.checkCancellation()
        try calls.validate()
        let ids = Set(conflicts.map(\.0))
        return try await calls.modify(recordsForSave(batch.filter { ids.contains($0.recordID) }, fetched: server))
    }

    /// A record that was there after all: `.ifServerRecordUnchanged` refuses exactly this way. Any
    /// other refusal stays what it is (load, reach, a bad record) and is not answered with a second write.
    static func isConflict(_ error: Error) -> Bool {
        (error as? CKError)?.code == .serverRecordChanged
    }

    /// A refusal for load goes first, so `recordMutation` and the bridge hold every record write back.
    private static func throwFirstFailure(
        _ results: [CKRecord.ID: Result<CKRecord, Error>], requested: [CKRecord],
    ) throws {
        let failures = results.compactMap { id, result -> (CKRecord.ID, Error)? in
            guard case let .failure(error) = result else { return nil }
            return (id, error)
        }.sorted { $0.0.recordName < $1.0.recordName }
        let waiting = failures.first { ($0.1 as? CKError)?.retryAfterSeconds != nil }
            ?? failures.first { isLoad($0.1) }
        if let cause = waiting ?? failures.first(where: { ($0.1 as? CKError)?.code != .batchRequestFailed })
            ?? failures.first {
            logSaveResultFailures(failures, requested: requested)
            throw cause.1
        }
    }

    static func preferredSaveFailure(_ error: Error) -> Error {
        guard let outer = error as? CKError, let partial = outer.partialErrorsByItemID else { return error }
        let failures = partial.compactMap { key, value -> (CKRecord.ID, Error)? in
            guard let id = key as? CKRecord.ID else { return nil }
            return (id, value)
        }.sorted { $0.0.recordName < $1.0.recordName }
        return failures.first(where: { ($0.1 as? CKError)?.code != .batchRequestFailed })?.1 ?? error
    }

    static func logSaveFailure(_ error: Error, requested: [CKRecord]) {
        logSaveDiagnosticLines(saveFailureDiagnosticLines(error, phase: "failed", requestedCount: requested.count))
    }

    private static func logSaveResultFailures(_ failures: [(CKRecord.ID, Error)], requested: [CKRecord]) {
        logSaveDiagnosticLines(saveResultFailureDiagnosticLines(failures, requestedCount: requested.count))
    }

    /// Keep entries below OSLog truncation while retaining the complete error-code diagnosis for one batch.
    private static let maximumDiagnosticBytes = 850
    private static let maximumDiagnosticRecords = 200
    private static let maximumUnderlyingErrors = 8
    private static let saveLog = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "companion-cloudkit")

    static func saveFailureDiagnosticLines(
        _ error: Error, phase: String, requestedCount: Int,
    ) -> [String] {
        let partials = partialRecordErrors(error)
        let records = partials.prefix(maximumDiagnosticRecords)
        let omitted = partials.count - records.count
        let summary = boundedDiagnosticLine(
            "CloudKit save \(phase) \(saveFailureCodes(error)) requestedCount=\(requestedCount) "
                + "perRecordCount=\(partials.count) omitted=\(omitted)",
        )
        return [summary] + records.enumerated().map { index, failure in
            perRecordDiagnosticLine(failure.0, error: failure.1, index: index)
        }
    }

    static func saveResultFailureDiagnosticLines(
        _ failures: [(CKRecord.ID, Error)], requestedCount: Int,
    ) -> [String] {
        let ordered = failures.sorted { $0.0.recordName < $1.0.recordName }
        let records = ordered.prefix(maximumDiagnosticRecords)
        let omitted = ordered.count - records.count
        let summary = boundedDiagnosticLine(
            "CloudKit save results outerCK=-1 ns=none:0 underlying=none requestedCount=\(requestedCount) "
                + "perRecordCount=\(ordered.count) omitted=\(omitted)",
        )
        return [summary] + records.enumerated().map { index, failure in
            perRecordDiagnosticLine(failure.0, error: failure.1, index: index)
        }
    }

    static func saveFailureCodes(_ error: Error) -> String {
        let outerCode = (error as? CKError)?.code.rawValue ?? -1
        let nsError = error as NSError
        let underlying = underlyingErrorCodes(nsError).joined(separator: ",")
        let normalizedUnderlying = underlying.isEmpty ? "none" : underlying
        return "outerCK=\(outerCode) ns=\(nsError.domain):\(nsError.code) "
            + "underlying=\(normalizedUnderlying)"
    }

    static func logSaveDiagnosticLines(_ lines: [String]) {
        for line in lines {
            saveLog.error("\(line, privacy: .public)")
        }
    }

    private static func underlyingErrorCodes(_ error: NSError) -> [String] {
        var codes: [String] = []
        var next: NSError? = error
        while let current = next, codes.count < maximumUnderlyingErrors {
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? Error else { break }
            let nsError = underlying as NSError
            codes.append("\(nsError.domain):\(nsError.code)")
            next = nsError
        }
        return codes
    }

    private static func partialRecordErrors(_ error: Error) -> [(CKRecord.ID, Error)] {
        guard let outer = error as? CKError else { return [] }
        return (outer.partialErrorsByItemID ?? [:]).compactMap { key, value -> (CKRecord.ID, Error)? in
            guard let id = key as? CKRecord.ID else { return nil }
            return (id, value)
        }.sorted { $0.0.recordName < $1.0.recordName }
    }

    private static func perRecordDiagnosticLine(_ id: CKRecord.ID, error: Error, index: Int) -> String {
        boundedDiagnosticLine(
            "CloudKit save perRecord[\(index)] \(saveFailureCodes(error)) id=\(boundedRecordName(id.recordName))",
        )
    }

    private static func boundedRecordName(_ value: String) -> String {
        let maximumBytes = 240
        guard value.utf8.count > maximumBytes else { return value }
        let half = (maximumBytes - 3) / 2
        let suffix = String(boundedUTF8(String(value.reversed()), maximumBytes: half).reversed())
        return "\(boundedUTF8(value, maximumBytes: half))...\(suffix)"
    }

    private static func boundedDiagnosticLine(_ value: String) -> String {
        boundedUTF8(value, maximumBytes: maximumDiagnosticBytes)
    }

    private static func boundedUTF8(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        let suffix = "..."
        var result = ""
        for character in value {
            let candidate = String(character)
            guard result.utf8.count + candidate.utf8.count + suffix.utf8.count <= maximumBytes else { break }
            result.append(character)
        }
        return result + suffix
    }
}
