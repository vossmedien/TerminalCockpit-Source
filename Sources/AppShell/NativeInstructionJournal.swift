import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import PersistenceAPI
import ReleaseChannelFeature

/// The durable journal behind the existing terminal input queue. It never types or retries input.
@MainActor
@Observable
final class NativeInstructionJournal {
    static let shared = NativeInstructionJournal()
    static let projectionLimit = 200

    @ObservationIgnored var persistence: (any NativeInstructionPersistence)?
    @ObservationIgnored private var initialization: Task<Void, Error>?
    private(set) var records: [String: NativeInstructionRecord] = [:] {
        didSet {
            waitingMemo = nil
            pruneMemo = nil
            newestMemo = nil
        }
    }

    /// `waitingRecords()`, filtered and sorted once per change of `records`: lead upkeep asked once
    /// per project and every loop pass (1711 sample: ~3 ms/s).
    @ObservationIgnored var waitingMemo: [NativeInstructionRecord]?
    /// `receipts(limit:)` sorted newest first once per change of `records`: the Inbox snapshot asked
    /// every five seconds (120 s sample of lab build 9001: ~56 samples sorting by UUID strings).
    @ObservationIgnored var newestMemo: [NativeInstructionReceipt]?
    /// See `pruneIndex()`; nil after every change of `records`.
    @ObservationIgnored var pruneMemo: PruneIndex?
    typealias Authorization = @MainActor @Sendable (NativeInstructionReceipt) async -> NativeInstructionReadiness
    @ObservationIgnored var authorizations: [String: Authorization] = [:]
    typealias Acceptance = @MainActor @Sendable (NativeInstructionReceipt) async -> (threadID: String, turnID: String)?
    @ObservationIgnored var acceptances: [String: Acceptance] = [:]
    @ObservationIgnored var reconciling = Set<String>()
    @ObservationIgnored var lastReconciled: [String: Date] = [:]
    /// Full projection rebuilds; a repeated lookup of a receipt the rebuild drops must not add one (TC#173).
    @ObservationIgnored private(set) var projectionRebuilds = 0

    enum Failure: Error {
        case notConfigured
        case conflictingIntent
        case concurrentTransition
        case invalidTransition
    }

    func configure(_ store: any NativeInstructionPersistence) async throws {
        if persistence != nil {
            return
        }
        if let initialization {
            return try await initialization.value
        }
        let task = Task { @MainActor in
            var recovered: [String: NativeInstructionRecord] = [:]
            for record in try await store.nativeInstructions(limit: Self.projectionLimit) {
                recovered[record.receipt.intentID] = record
            }
            try await recovered.merge(Self.recoverPendingRecords(store), uniquingKeysWith: { _, current in current })
            pruneProjection(recovered)
            persistence = store
            for record in recovered.values {
                CockpitOrchestratorWorkers.restoreAcceptedGoal(record)
            }
        }
        initialization = task
        defer { initialization = nil }
        try await task.value
    }

    func lookup(_ intentID: String) async throws -> NativeInstructionRecord? {
        guard let persistence else { throw Failure.notConfigured }
        let record = try await persistence.nativeInstruction(intentID: intentID)
        if let record {
            remember(record)
        }
        return record
    }

    func claim(_ proposed: NativeInstructionRecord) async throws -> NativeInstructionRecord {
        guard let persistence else { throw Failure.notConfigured }
        let stored = try await persistence.claimNativeInstruction(proposed)
        if let mismatch = Self.claimMismatch(stored, proposed) {
            CockpitOrchestrationLog.logger.error(
                "native claim \(proposed.receipt.intentID, privacy: .public) mismatch \(mismatch, privacy: .public)",
            )
            throw Self.conflict(at: #fileID, line: #line)
        }
        remember(stored)
        return stored
    }

    /// The caller awaits this before any transport byte. Failure never authorizes a send.
    @discardableResult
    func transition(
        _ intentID: String, to phase: NativeInstructionReceipt.Phase, detail: String? = nil,
        observedThreadID: String? = nil, nativeTurnID: String? = nil,
        baselineTurnIDs: [String]? = nil, nativeTargetTurnID: String? = nil,
        goalObservation: NativeInstructionGoalObservation? = nil,
        projectLeadRuntimeRevision: String? = nil,
        forwardedTo: ProjectLeadBinding? = nil,
        expectedReceipt: NativeInstructionReceipt? = nil,
    ) async throws -> NativeInstructionReceipt {
        guard let persistence else { throw Failure.notConfigured }
        guard var record = try await lookup(intentID) else { throw Self.conflict(at: #fileID, line: #line) }
        let old = record.receipt
        guard expectedReceipt == nil || expectedReceipt == old else { throw Failure.concurrentTransition }
        record.receipt.phase = phase
        record.receipt.detail = detail
        record.receipt.updatedAt = Date()
        if let forwardedTo {
            record.receipt.forwardedTo = forwardedTo
        }
        if old.phase == .waiting, phase == .sending {
            record.receipt.sendingAt = record.receipt.updatedAt
            record.receipt.baselineTurnIDs = baselineTurnIDs
            record.receipt.nativeTargetTurnID = nativeTargetTurnID
        }
        guard old.revision < Int.max else { throw Failure.invalidTransition }
        record.receipt.revision += 1
        if let observedThreadID {
            record.receipt.observedThreadID = observedThreadID
        }
        if let nativeTurnID {
            record.receipt.nativeTurnID = nativeTurnID
        }
        if let goalObservation {
            record.receipt.goalObservation = goalObservation
        }
        if let projectLeadRuntimeRevision {
            record.receipt.projectLeadRuntimeRevision = projectLeadRuntimeRevision
        }
        return try await saveTransition(record, replacing: old, store: persistence)
    }

    /// Only a successful durable CAS grants the caller permission to perform the native launch.
    func bindPlannedLaunch(_ intentID: String, to actual: NativeInstructionTarget) async throws
        -> NativeInstructionReceipt {
        guard let persistence, var record = try await lookup(intentID), record.receipt.launchPlan != nil else {
            throw Failure.notConfigured
        }
        let old = record.receipt
        if let mismatch = Self.launchTargetMismatch(old, actual) {
            CockpitOrchestrationLog.logger.error(
                "bind planned launch \(intentID, privacy: .public) mismatch \(mismatch, privacy: .public)",
            )
            throw Self.conflict(at: #fileID, line: #line)
        }
        guard let revision = actual.runtimeRevision else { throw Self.conflict(at: #fileID, line: #line) }
        if old.launchState == .bound {
            guard old.observedRuntimeRevision == revision else { throw Self.conflict(at: #fileID, line: #line) }
            return old
        }
        record.receipt.launchState = .bound
        record.receipt.observedRuntimeRevision = revision
        record.receipt.observedThreadID = actual.threadID
        record.receipt.updatedAt = Date()
        guard old.revision < Int.max else { throw Failure.invalidTransition }
        record.receipt.revision += 1
        return try await saveTransition(record, replacing: old, store: persistence)
    }

    func markLaunchUnknown(_ intentID: String, reason: String? = nil) async throws {
        guard let persistence, var record = try await lookup(intentID) else { throw Failure.notConfigured }
        let old = record.receipt
        guard old.launchState == .launching else { return }
        record.receipt.launchState = .unknown
        record.receipt.updatedAt = Date()
        // The refusal's reason survives the unclear state: the user and the coordinator see why the
        // lead did not start instead of a bare "ungeklärt" (review 6, point 3).
        let reasonText = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let named = reasonText.isEmpty
            ? "Workerstart ungeklärt; nur bestehendes Ziel abgleichen, keinen Zweitstart."
            : "Workerstart ungeklärt: \(reasonText); nur bestehendes Ziel abgleichen, keinen Zweitstart."
        record.receipt.detail = named
        guard old.revision < Int.max else { throw Failure.invalidTransition }
        record.receipt.revision += 1
        _ = try await saveTransition(record, replacing: old, store: persistence)
    }

    /// The account-transfer counterpart of `transition`: the same intent follows its lead to the
    /// other account. Only a still-unsent input qualifies; the store's CAS decides.
    @discardableResult
    func saveTransition(
        _ record: NativeInstructionRecord, replacing old: NativeInstructionReceipt,
        store: any NativeInstructionPersistence,
    ) async throws -> NativeInstructionReceipt {
        if !old.permitsReplacement(by: record.receipt) {
            // The legacy notice exception needs the stored origin/body, never a caller's new payload.
            guard let original = try await lookup(old.intentID), original.receipt == old,
                  original.text == record.text, original.senderIdentifier == record.senderIdentifier,
                  original.workDraft == record.workDraft, original.permitsReplacement(by: record.receipt)
            else { throw Failure.invalidTransition }
        }
        guard try await store.transitionNativeInstruction(record.receipt, expectedRevision: old.revision) else {
            throw Failure.concurrentTransition
        }
        remember(record)
        CockpitOrchestratorWorkers.restoreAcceptedGoal(record, previous: old)
        return record.receipt
    }

    func remember(_ record: NativeInstructionRecord) {
        guard records[record.receipt.intentID] != record, !wouldPrune(record) else { return }
        var projection = records
        projection[record.receipt.intentID] = record
        pruneProjection(projection)
    }

    private func pruneProjection(_ projection: [String: NativeInstructionRecord]) {
        projectionRebuilds += 1
        // Sorts keys, not records: copying each receipt per comparison cost a third of the main thread (1753).
        let pendingKeys = projection.compactMap { $0.value.receipt.isUnresolved ? $0.key : nil }
        // `queuedAt` alone leaves ties at the retention boundary arbitrary, so the prune dropped a
        // different receipt on every pass and `remember` rebuilt it again. The receiptID breaks the tie
        // in exactly the order `PruneIndex` counts (TC#178).
        let settled = projection.compactMap { entry -> (Date, String, String)? in
            let receipt = entry.value.receipt
            return receipt.isUnresolved ? nil : (receipt.queuedAt, receipt.receiptID.uuidString, entry.key)
        }
        let keptKeys = pendingKeys + settled.sorted {
            $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 > $1.1
        }.prefix(Self.projectionLimit).map(\.2)
        // Compare the retained result before publishing, so an old SQL receipt cannot invalidate the cockpit.
        let retained = Self.keyed(keptKeys.compactMap { projection[$0] }, keepingReportLaunchesFrom: projection)
        if records != retained {
            records = retained
        }
        // An open package can query an older SQL receipt outside this projection. Preserve its
        // current cooldown without retaining every historical receipt or creating another ledger.
        lastReconciled = lastReconciled.filter {
            records[$0.key] != nil || Date().timeIntervalSince($0.value) < 30
        }
    }
}
