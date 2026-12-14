import Foundation
import Observation
import OrchestrationFeature

/// Wakes the Inbox projection loop on a signal instead of a fixed 5 s tick. A signal that arrives
/// while no one waits is kept (one flag), so a burst yields one pass.
@MainActor
final class CockpitInboxWake {
    static let shared = CockpitInboxWake()
    /// Bursts coalesce: at most one pass per second.
    static let minimumPassInterval: Duration = .seconds(1)
    /// Safety net for inputs without a signal (sessions, receipts, history); also the unchanged-pass bound.
    static let safetyNet: Duration = .seconds(60)

    private var pending = true
    private var waiter: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    private var observed: ObjectIdentifier?

    func signal() {
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: true)
        } else {
            pending = true
        }
    }

    /// Returns true when a signal ended the wait, false when the timeout did.
    func wait(timeout: Duration) async -> Bool {
        if pending {
            pending = false; return true
        }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.expire(id)
        }
        let signalled = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter = (id, continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.expire(id) }
        }
        timer.cancel()
        return signalled
    }

    private func expire(_ id: UUID) {
        guard let current = waiter, current.id == id else { return }
        waiter = nil
        current.continuation.resume(returning: false)
    }

    /// One-shot observation of the coordinator state (`stateChangeCount` follows `state`); re-armed per pass.
    func observe(_ controller: OrchestrationController?) {
        guard let controller, observed != ObjectIdentifier(controller) else { return }
        observed = ObjectIdentifier(controller)
        withObservationTracking {
            _ = controller.state
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observed = nil
                self?.signal()
            }
        }
    }
}
