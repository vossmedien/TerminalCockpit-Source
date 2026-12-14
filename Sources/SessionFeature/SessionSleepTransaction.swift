import Foundation

/// Runs under the caller's existing exclusive typing/lifecycle lease, never a second session manager.
/// Validation must renew original identities and local protection after every suspension and signal.
@MainActor
public enum SessionSleepTransaction {
    public typealias Validation = @Sendable () async throws -> Void
    public typealias Persistence = @MainActor (SessionSleepRecord) async throws -> Void

    public static func sleep(
        anchor: SessionSleepAnchor, reason: SessionSleepReason,
        persist: Persistence, validate authorization: @escaping Validation,
        stopFrontend: @MainActor (@escaping Validation) async throws -> Bool,
        stopBackend: @MainActor (@escaping Validation) async throws -> SessionSleepBackendOutcome,
    ) async throws -> SessionSleepRecord {
        guard anchor.isValid else { throw SessionSleepTransactionError.invalidAnchor }
        let validate: Validation = {
            try Task.checkCancellation()
            try await authorization()
            try Task.checkCancellation()
        }
        try await validate()
        var record = SessionSleepRecord(anchor: anchor, reason: reason, phase: .preparing)
        // A crash after effects begin must leave an original resume anchor and a restore fence.
        try await persist(record)
        do {
            try await validate()
            let frontendEnded = try await stopFrontend(validate)
            record = .init(
                anchor: anchor, reason: reason, phase: .unknown, frontendEnded: frontendEnded,
                diagnostic: "frontendEndUnconfirmed",
            )
            try await validate()
            guard frontendEnded else { return try await save(record, persist: persist) }
            let backend = try await stopBackend(validate)
            record = .init(
                anchor: anchor, reason: reason, phase: .unknown, frontendEnded: true, backend: backend,
                diagnostic: "backendEndUnconfirmed",
            )
            try await validate()
            guard backend != .unknown else { return try await save(record, persist: persist) }
            record = .init(
                anchor: anchor, reason: reason, phase: .sleeping, frontendEnded: true, backend: backend,
            )
            try await persist(record)
            try await validate()
            return record
        } catch {
            let uncertain = SessionSleepRecord(
                anchor: anchor, reason: reason, phase: .unknown,
                frontendEnded: record.frontendEnded, backend: record.backend, diagnostic: "sleepInterrupted",
            )
            // Failure to persist is an error, never a successful sleep. Preparing still fences restore.
            try await persist(uncertain)
            throw error
        }
    }

    /// Explicit target-only resume. The injected existing resume path owns RM-01 admission;
    /// this transaction creates neither a start reservation, a Goal nor an input message.
    /// A stranded sleep resumes the same way: its frontend ended, the existing restore path decides the backend.
    public static func resume(
        _ sleeping: SessionSleepRecord, persist: Persistence, validate authorization: @escaping Validation,
        resumeOriginal: @MainActor (@escaping Validation) async throws -> Void,
        verifyOriginal: @MainActor () async throws -> Void,
    ) async throws -> SessionSleepRecord {
        guard sleeping.isResumable, sleeping.anchor.isValid else {
            throw SessionSleepTransactionError.unconfirmedSleep
        }
        let validate: Validation = {
            try Task.checkCancellation()
            try await authorization()
            try Task.checkCancellation()
        }
        try await validate()
        try await persist(.init(
            anchor: sleeping.anchor, reason: sleeping.reason, phase: .resuming,
            frontendEnded: sleeping.frontendEnded, backend: sleeping.backend,
        ))
        do {
            try await validate()
            try await resumeOriginal(validate)
            try await validate()
            try await verifyOriginal()
            try await validate()
            let awake = SessionSleepRecord(anchor: sleeping.anchor, reason: sleeping.reason, phase: .awake)
            try await persist(awake)
            try await validate()
            return awake
        } catch {
            try await persist(.init(
                anchor: sleeping.anchor, reason: sleeping.reason, phase: .unknown,
                diagnostic: "resumeUnconfirmed",
            ))
            throw error
        }
    }

    private static func save(_ record: SessionSleepRecord, persist: Persistence) async throws -> SessionSleepRecord {
        try await persist(record)
        return record
    }
}

public enum SessionSleepTransactionError: Error {
    case invalidAnchor
    case unconfirmedSleep
}
