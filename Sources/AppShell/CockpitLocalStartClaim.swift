import os

/// Who ends a reserved local start. A caller that stopped between its reservation and `begin` (a
/// cancelled evaluation, a withdrawn authorization) held the original for the rest of the app run:
/// every later coordinator start got `startInFlight`, shown as "nicht verbunden" (31.10.2026). The
/// first side to claim decides, so a start given up is never begun afterwards.
struct CockpitLocalStartClaim: Sendable {
    private enum State {
        case reserved
        case begun
        case abandoned
    }

    private let state = OSAllocatedUnfairLock(initialState: State.reserved)

    func begin() -> Bool {
        claim(.begun)
    }

    func abandon() -> Bool {
        claim(.abandoned)
    }

    private func claim(_ next: State) -> Bool {
        state.withLock { current in
            guard current == .reserved else { return false }
            current = next
            return true
        }
    }
}
