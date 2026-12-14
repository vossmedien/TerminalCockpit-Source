import CoreDomain
import Foundation
import PersistenceAPI

/// The sole phase machine. Provider adapters perform native operations, never choose a second path.
@MainActor
public final class RuntimeSwitchCoordinator {
    private let store: any RuntimeSwitchTransactionStoring
    private var inFlight = Set<SessionID>()

    private final class State {
        var record: RuntimeSwitchTransaction
        init(_ record: RuntimeSwitchTransaction) {
            self.record = record
        }
    }

    public init(store: any RuntimeSwitchTransactionStoring) {
        self.store = store
    }

    public func execute(
        _ intent: RuntimeSwitchIntent, adapter: any RuntimeSwitchAdapting,
    ) async throws -> RuntimeSwitchTransaction {
        guard inFlight.insert(intent.source.id).inserted else { throw RuntimeSwitchTransactionError.busy }
        defer { inFlight.remove(intent.source.id) }
        let lease = try await store.acquire(sessionID: intent.source.id)
        defer { lease.release() }
        let state = try await State(store.begin(intent))
        guard !state.record.phase.isTerminal else { return state.record }
        do {
            try adapter.authorize(state.record)
            try await recoverIfNeeded(state, adapter: adapter)
            return try await drive(state, adapter: adapter)
        } catch {
            // A held/uncertain writer cannot be made safe by blindly retrying a start or rollback.
            if state.record.phase == .held {
                throw error
            }
            try await fail(state, error: error, adapter: adapter)
            throw error
        }
    }

    /// A restart does not renew the caller's ephemeral grant to start a different runtime.
    /// End the bound target first, then leave the original available under fresh native gates.
    public func rollBackInterrupted(
        _ intent: RuntimeSwitchIntent, adapter: any RuntimeSwitchAdapting,
    ) async throws -> RuntimeSwitchTransaction {
        guard inFlight.insert(intent.source.id).inserted else { throw RuntimeSwitchTransactionError.busy }
        defer { inFlight.remove(intent.source.id) }
        let lease = try await store.acquire(sessionID: intent.source.id)
        defer { lease.release() }
        let state = try await State(store.begin(intent))
        guard !state.record.phase.isTerminal else { return state.record }
        if state.record.phase == .preparing || state.record.phase == .prepared {
            try await change(state, phase: .rolledBack)
            return state.record
        }
        // Acceptance was confirmed and the target binding persisted before `committing`: roll forward.
        // Stopping a target that already owns context and goal would orphan its work.
        if state.record.phase == .committing, state.record.target != nil {
            try await change(state, phase: .committed)
            return state.record
        }
        try await change(state, phase: .rollingBack)
        do {
            try await adapter.rollback(state.record)
            try await change(state, phase: .rolledBack)
        } catch {
            try await change(state, phase: .held) { $0.failure = error.localizedDescription }
            throw error
        }
        return state.record
    }

    /// A switch whose tile no longer exists, or was rebound to neither its source nor its target while
    /// stopped: no writer of it can run in that tile, so it closes as rolled back without a native step.
    /// The caller proves both; nothing here stops, starts or rebinds (12.11.2026: 13 such journals held
    /// since 3.11., and one blocked every restore of its tile).
    public func closeSuperseded(
        _ intent: RuntimeSwitchIntent, reason: String,
    ) async throws -> RuntimeSwitchTransaction {
        guard inFlight.insert(intent.source.id).inserted else { throw RuntimeSwitchTransactionError.busy }
        defer { inFlight.remove(intent.source.id) }
        let lease = try await store.acquire(sessionID: intent.source.id)
        defer { lease.release() }
        let state = try await State(store.begin(intent))
        guard !state.record.phase.isTerminal else { return state.record }
        try await change(state, phase: .rolledBack) {
            let note = "Ohne Rücknahme abgeschlossen: \(reason)"
            $0.failure = [$0.failure, note].compactMap(\.self).joined(separator: " ")
        }
        return state.record
    }

    private func drive(_ state: State, adapter: any RuntimeSwitchAdapting) async throws -> RuntimeSwitchTransaction {
        while !state.record.phase.isTerminal {
            try Task.checkCancellation()
            try adapter.authorize(state.record)
            switch state.record.phase {
            case .preparing:
                try await prepare(state, adapter: adapter)
            case .prepared:
                try await quiesce(state, adapter: adapter)
            case .quiesced:
                try await start(state, adapter: adapter)
            case .awaitingAcceptance:
                guard try await adapter.confirmAcceptance(state.record) else { return state.record }
                try await change(state, phase: .committing)
                try await adapter.commit(state.record)
                try await change(state, phase: .committed)
            case .rollingBack:
                try await adapter.rollback(state.record)
                try await change(state, phase: .rolledBack)
            case .held: return state.record
            default: throw RuntimeSwitchTransactionError.invalidState
            }
        }
        return state.record
    }

    private func prepare(_ state: State, adapter: any RuntimeSwitchAdapting) async throws {
        // A running delivery is a hard precondition (SPAR-AC-9): never cut it off to switch.
        if let reason = try await adapter.deliveryInProgress(state.record) {
            throw RuntimeSwitchTransactionError.deliveryRunning(reason)
        }
        let prepared = try await adapter.prepare(state.record)
        try await change(state, phase: .prepared) { $0.goal = prepared.goal; $0.handoff = prepared.handoff }
    }

    private func quiesce(_ state: State, adapter: any RuntimeSwitchAdapting) async throws {
        try await change(state, phase: .quiescing)
        let handoff = try await adapter.quiesce(state.record)
        try await change(state, phase: .quiesced) { $0.handoff = handoff }
    }

    private func start(_ state: State, adapter: any RuntimeSwitchAdapting) async throws {
        try await change(state, phase: .starting)
        try await adapter.start(state.record) { [self, state] target in
            try validate(target, for: state.record.intent)
            try await change(state, phase: .starting) { $0.target = target }
        }
        guard state.record.target != nil else { throw RuntimeSwitchTransactionError.invalidState }
        try await change(state, phase: .awaitingAcceptance)
    }

    private func recoverIfNeeded(_ state: State, adapter: any RuntimeSwitchAdapting) async throws {
        guard [.quiescing, .starting, .committing, .rollingBack, .held].contains(state.record.phase) else { return }
        switch try await adapter.recover(state.record) {
        case .awaitingAcceptance:
            guard state.record.target != nil else { throw RuntimeSwitchTransactionError.invalidState }
            try await change(state, phase: .awaitingAcceptance)
        case .rollback:
            try await change(state, phase: .rollingBack)
        case let .held(reason):
            try await change(state, phase: .held) { $0.failure = reason }
        }
    }

    private func fail(_ state: State, error: any Error, adapter: any RuntimeSwitchAdapting) async throws {
        let message = error.localizedDescription
        if state.record.phase == .preparing || state.record.phase == .prepared {
            try await change(state, phase: .rolledBack) { $0.failure = message }
            return
        }
        try await change(state, phase: .rollingBack) { $0.failure = message }
        do {
            try await adapter.rollback(state.record)
            try await change(state, phase: .rolledBack)
        } catch {
            try await change(state, phase: .held) { $0.failure = message + " Rücknahme: " + error.localizedDescription }
            throw error
        }
    }

    private func validate(_ target: PersistedSessionReference, for intent: RuntimeSwitchIntent) throws {
        guard target.id == intent.source.id, target.projectID == intent.source.projectID,
              target.accountID == intent.target.accountID, target.model == intent.target.model,
              intent.target.reasoningEffort.map({ $0 == target.reasoning }) ?? true,
              target.threadID?.isEmpty == false, target.workingDirectory == intent.source.workingDirectory,
              target.permissions == intent.source.permissions, target.memory == intent.source.memory,
              target.computerUsePolicy == intent.source.computerUsePolicy else {
            throw RuntimeSwitchTransactionError.invalidState
        }
    }

    private func change(
        _ state: State, phase: RuntimeSwitchPhase,
        update: (inout RuntimeSwitchTransaction) -> Void = { _ in },
    ) async throws {
        let revision = state.record.revision
        var next = state.record
        next.phase = phase
        next.revision += 1
        update(&next)
        try await store.save(next, expectedRevision: revision)
        state.record = next
    }
}
