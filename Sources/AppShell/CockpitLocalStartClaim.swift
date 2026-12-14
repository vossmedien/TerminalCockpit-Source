import os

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
