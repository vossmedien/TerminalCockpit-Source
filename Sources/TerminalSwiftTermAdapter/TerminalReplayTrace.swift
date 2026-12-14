/// Bounded renderer history with the CLI's startup bytes kept separately, like the PTY host's
/// `OutputRing`. A renderer reset needs the initial mouse, alternate-screen and keyboard modes;
/// retaining only the output suffix loses them once a long session fills its history.
struct TerminalReplayTrace {
    /// The combined bound for startup bytes and recent output, not just the recent ring.
    let capacity: Int
    let preambleCapacity: Int
    private var preamble: [UInt8] = []
    private var recent: BoundedTerminalTrace
    private var received: UInt64 = 0

    init(capacity: Int, preambleCapacity: Int = 64 * 1024) {
        precondition(capacity > 0 && preambleCapacity >= 0)
        self.capacity = capacity
        self.preambleCapacity = min(preambleCapacity, capacity / 2)
        recent = BoundedTerminalTrace(capacity: capacity - self.preambleCapacity)
    }

    /// The preamble's part before the suffix begins; their overlap is never replayed twice.
    private var retainedPreambleCount: Int {
        Int(min(received - UInt64(recent.count), UInt64(preamble.count)))
    }

    var count: Int {
        retainedPreambleCount + recent.count
    }

    var bytes: [UInt8] {
        let prefixCount = retainedPreambleCount
        guard prefixCount > 0 else { return recent.bytes }
        return Array(preamble.prefix(prefixCount)) + recent.bytes
    }

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        if preamble.count < preambleCapacity {
            preamble.append(contentsOf: bytes.prefix(preambleCapacity - preamble.count))
        }
        received += UInt64(bytes.count)
        recent.append(bytes)
    }
}
