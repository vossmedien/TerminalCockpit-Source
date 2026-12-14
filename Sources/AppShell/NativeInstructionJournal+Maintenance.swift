import CoreDomain
import Foundation

extension NativeInstructionJournal {
    /// Puts an input that never reached the terminal back to waiting and back into its queue.
    /// `redelivery` is the one recovery of an `unknown` brief; otherwise the dispatcher proved its
    /// own `sending` attempt left no byte (`CoreDomain.returnsUnsentClaudeInput`).
    @discardableResult
    func returnUnsent(
        _ intentID: String, expected: NativeInstructionReceipt, redelivery: Bool, detail: String,
    ) async throws -> NativeInstructionRecord {
        guard let persistence, var record = try await lookup(intentID) else { throw Failure.notConfigured }
        let old = record.receipt
        guard old == expected else { throw Failure.concurrentTransition }
        guard old.revision < Int.max else { throw Failure.invalidTransition }
        record.receipt.phase = .waiting
        record.receipt.detail = detail
        record.receipt.updatedAt = Date()
        record.receipt.sendingAt = nil
        record.receipt.baselineTurnIDs = nil
        record.receipt.nativeTargetTurnID = nil
        if redelivery {
            record.receipt.unsentRedeliveryAt = record.receipt.updatedAt
        }
        record.receipt.revision += 1
        record.receipt = try await saveTransition(record, replacing: old, store: persistence)
        CockpitWorkerLinks.shared.queueNativeInstruction(record)
        return record
    }

    /// The one fresh-session redelivery of a lost first brief (`canRedeliverInFreshSession`), bound to the new
    /// process and conversation of the same tile, and queued again (TC#153).
    func redeliverInFreshSession(
        _ intentID: String, expected: NativeInstructionReceipt, to actual: NativeInstructionTarget,
    ) async throws -> NativeInstructionRecord {
        guard let persistence, var record = try await lookup(intentID) else { throw Failure.notConfigured }
        guard record.receipt == expected else { throw Failure.concurrentTransition }
        guard actual.sessionID == expected.target.sessionID, let revision = actual.runtimeRevision,
              let thread = actual.threadID, let next = expected.redeliveringInFreshSession(
                  runtimeRevision: revision, threadID: thread,
                  detail: "Starttext auch nach erneuter Zustellung nicht angenommen; einmal in frischer Session.",
              ) else { throw Self.conflict(at: #fileID, line: #line) }
        record.receipt = next
        record.receipt = try await saveTransition(record, replacing: expected, store: persistence)
        CockpitWorkerLinks.shared.queueNativeInstruction(record)
        return record
    }

    func recoverUnsentLaunch(
        _ intentID: String, to actual: NativeInstructionTarget, previousRevision: String,
        authorize: @MainActor () async throws -> Void,
    ) async throws -> NativeInstructionReceipt {
        guard let persistence, var record = try await lookup(intentID) else { throw Failure.notConfigured }
        let old = record.receipt
        guard old.canRecoverUnsentLaunch, old.observedRuntimeRevision == previousRevision,
              actual.sessionID == old.target.sessionID, actual.accountID == old.target.accountID,
              actual.projectID == old.target.projectID, actual.engineIdentifier == old.target.engineIdentifier,
              actual.threadID == nil, let revision = actual.runtimeRevision, revision != previousRevision,
              !revision.isEmpty else { throw Self.conflict(at: #fileID, line: #line) }
        try await authorize()
        record.receipt.recoveredFromRuntimeRevision = previousRevision
        record.receipt.observedRuntimeRevision = revision
        record.receipt.updatedAt = Date()
        guard old.revision < Int.max else { throw Failure.invalidTransition }
        record.receipt.revision += 1
        return try await saveTransition(record, replacing: old, store: persistence)
    }

    /// Only a successful durable CAS grants the caller permission to perform the native launch.
    func beginPlannedLaunch(_ intentID: String) async throws -> Bool {
        guard let persistence, var record = try await lookup(intentID), record.receipt.launchPlan != nil else {
            throw Failure.notConfigured
        }
        let old = record.receipt
        guard old.launchState == .planned, old.phase == .waiting else { return false }
        record.receipt.launchState = .launching
        record.receipt.updatedAt = Date()
        record.receipt.launchBeganAt = record.receipt.updatedAt
        guard old.revision < Int.max else { throw Failure.invalidTransition }
        record.receipt.revision += 1
        guard old.permitsReplacement(by: record.receipt) else { throw Failure.invalidTransition }
        guard try await persistence.transitionNativeInstruction(record.receipt, expectedRevision: old.revision) else {
            _ = try await lookup(intentID)
            return false
        }
        remember(record)
        return true
    }

    /// The account-transfer counterpart of `transition`: the same intent follows its lead to the
    /// other account. Only a still-unsent input qualifies; the store's CAS decides.
    @discardableResult
    func rebindAccount(_ intentID: String, to binding: ProjectLeadBinding) async throws
        -> NativeInstructionReceipt {
        guard let persistence, let record = try await lookup(intentID),
              let next = record.receipt.rebindingAccount(to: binding) else {
            throw Failure.invalidTransition
        }
        guard try await persistence.rebindNativeInstructionAccount(
            next, expectedRevision: record.receipt.revision,
        ) else {
            _ = try await lookup(intentID)
            throw Failure.concurrentTransition
        }
        remember(NativeInstructionRecord(
            receipt: next, text: record.text, senderIdentifier: record.senderIdentifier,
            workDraft: record.workDraft,
        ))
        return next
    }
}
