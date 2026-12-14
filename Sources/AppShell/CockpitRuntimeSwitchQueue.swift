import CoreDomain
import Foundation
import OrchestrationFeature

/// Who switches which tile right now. Until 16.11.2026 one app-wide flag refused every manual switch
/// while any batch ran ("Sammelwechsel läuft bereits", 088–090, 094–097), even one on other tiles. A
/// manual batch now waits only for its own tiles; automatic work still stays out while anything runs.
@MainActor
enum CockpitRuntimeSwitchQueue {
    /// Tiles a batch holds from its admission to its end.
    private(set) static var busy = Set<SessionID>()
    /// Tiles switched at once inside one manual batch. A running tile waits for its handover; the
    /// others need not wait behind it (16.11.2026: 85 tiles took over an hour one by one).
    static let maxConcurrentTiles = 4
    static let pollInterval: Duration = .milliseconds(500)
    /// External requests run in their own task, never in an abandonable loop slot (087, 092).
    private(set) static var requests: [String: Task<Void, Never>] = [:]
    /// Serializes "policy version will change" with its native write across parallel tiles.
    private static var modelChoiceHeld = false

    static func overlaps(_ ids: Set<SessionID>) -> Bool {
        !busy.isDisjoint(with: ids)
    }

    /// Takes the tiles at once or not at all (automatic batches).
    static func tryAcquire(_ ids: Set<SessionID>) -> Bool {
        guard !overlaps(ids) else { return false }
        busy.formUnion(ids)
        return true
    }

    /// Stands for the coordinator in `busy`; no workspace tile carries this ID.
    static let coordinatorSlot = SessionID(
        rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xC0, 0x0D)),
    )

    /// Waits until no other batch holds one of these tiles, then takes them. `waiting` names the wait
    /// at once and again every minute (it renews an external request's running claim); false when the
    /// waiting task was cancelled.
    static func acquire(_ ids: Set<SessionID>, waiting: (Set<SessionID>) -> Void) async -> Bool {
        var polls = 0
        while overlaps(ids) {
            if polls % 120 == 0 {
                waiting(busy.intersection(ids))
            }
            polls += 1
            guard await (try? Task.sleep(for: pollInterval)) != nil else { return false }
        }
        busy.formUnion(ids)
        return true
    }

    /// A coordinator switch outside a batch waits until no batch holds the shared coordinator pause:
    /// its new settings would otherwise keep the coordinator paused after that batch.
    static func acquireCoordinator() async -> Bool {
        while CockpitBulkCoordinatorPause.holders > 0 || overlaps([coordinatorSlot]) {
            guard await (try? Task.sleep(for: pollInterval)) != nil else { return false }
        }
        busy.insert(coordinatorSlot)
        return true
    }

    static func release(_ ids: Set<SessionID>) {
        busy.subtract(ids)
    }

    /// Starts an external request once; a second pass over the same claimed ID does nothing.
    static func start(_ id: String, _ work: @escaping @MainActor () async -> Void) {
        guard requests[id] == nil else { return }
        requests[id] = Task { @MainActor in
            await work()
            requests[id] = nil
        }
    }

    static func withModelChoice<T>(_ work: () async throws -> T) async rethrows -> T {
        while modelChoiceHeld, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        // A cancelled waiter goes on without the gate and never releases another's hold.
        let owns = !modelChoiceHeld
        modelChoiceHeld = true
        defer {
            if owns {
                modelChoiceHeld = false
            }
        }
        return try await work()
    }
}

/// The coordinator pause that every concurrent batch shares: the first pauses, the last restores, and
/// the binding they all account their own policy writes on is one.
@MainActor
enum CockpitBulkCoordinatorPause {
    private(set) static var holders = 0
    static var resumes = false
    static var binding: OrchestrationSettings?

    /// True for the first holder, which must pause the coordinator.
    static func enter() -> Bool {
        holders += 1
        return holders == 1
    }

    /// True for the last holder, which may restore the coordinator.
    static func leave() -> Bool {
        holders = max(0, holders - 1)
        return holders == 0
    }
}
