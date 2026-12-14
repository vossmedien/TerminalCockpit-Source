/// Bounded output history of one session, addressed by absolute byte offsets.
///
/// The first bytes are kept apart: a TUI switches its modes (alternate screen, mouse reporting,
/// bracketed paste, keyboard protocol) right at the start, and a replay that lost them would
/// leave the reattached terminal in the wrong modes.
struct OutputRing {
    let capacity: Int
    let preambleCapacity: Int
    private(set) var preamble: [UInt8] = []
    private var storage: [UInt8] = []
    private var head = 0
    /// Total bytes ever appended; the offset right after the newest byte.
    private(set) var total: UInt64 = 0

    init(capacity: Int = 2 * 1024 * 1024, preambleCapacity: Int = 64 * 1024) {
        self.capacity = capacity
        self.preambleCapacity = preambleCapacity
    }

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        if preamble.count < preambleCapacity {
            preamble += bytes.prefix(preambleCapacity - preamble.count)
        }
        total += UInt64(bytes.count)
        guard capacity > 0 else { return }
        let chunk = bytes.suffix(capacity)
        guard !chunk.isEmpty else { return }
        if chunk.count == capacity {
            storage = Array(chunk)
            head = 0
            return
        }
        let free = capacity - storage.count
        if free > 0 {
            let take = min(free, chunk.count)
            storage.append(contentsOf: chunk.prefix(take))
            let rest = chunk.dropFirst(take)
            if !rest.isEmpty {
                overwriteRing(rest)
            }
        } else {
            overwriteRing(chunk)
        }
    }

    private mutating func overwriteRing(_ slice: ArraySlice<UInt8>) {
        let firstCount = min(capacity - head, slice.count)
        storage.replaceSubrange(head ..< (head + firstCount), with: slice.prefix(firstCount))
        let remaining = slice.dropFirst(firstCount)
        if !remaining.isEmpty {
            storage.replaceSubrange(0 ..< remaining.count, with: remaining)
            head = remaining.count % capacity
        } else {
            head = (head + firstCount) % capacity
        }
    }

    /// Oldest offset still held in the ring.
    var oldest: UInt64 {
        total - UInt64(storage.count)
    }

    /// Where `bytes(from: offset)` starts: `offset`, or the oldest byte held when it is older.
    func start(from offset: UInt64) -> UInt64 {
        max(offset, oldest)
    }

    /// Everything from `offset` on that is still held; older bytes are skipped.
    func bytes(from offset: UInt64) -> [UInt8] {
        let start = start(from: offset)
        guard start < total else { return [] }
        var result: [UInt8] = []
        result.reserveCapacity(Int(total - start))
        appendBytes(from: start, into: &result)
        return result
    }

    /// What a new viewer needs to rebuild the screen: the preamble when the ring no longer
    /// starts at the beginning, then the ring.
    func replay() -> [UInt8] {
        let ringCount = Int(total - oldest)
        guard oldest > 0 else {
            var result: [UInt8] = []
            result.reserveCapacity(ringCount)
            appendBytes(from: oldest, into: &result)
            return result
        }
        let preambleCount = Int(min(oldest, UInt64(preamble.count)))
        var result: [UInt8] = []
        result.reserveCapacity(preambleCount + ringCount)
        result.append(contentsOf: preamble.prefix(preambleCount))
        appendBytes(from: oldest, into: &result)
        return result
    }

    private func appendBytes(from start: UInt64, into destination: inout [UInt8]) {
        guard start < total else { return }
        let skip = Int(start - oldest)
        if storage.count < capacity {
            destination.append(contentsOf: storage[skip...])
            return
        }
        let tailCount = capacity - head
        if skip < tailCount {
            destination.append(contentsOf: storage[(head + skip)...])
            destination.append(contentsOf: storage[..<head])
        } else {
            destination.append(contentsOf: storage[(skip - tailCount) ..< head])
        }
    }
}
