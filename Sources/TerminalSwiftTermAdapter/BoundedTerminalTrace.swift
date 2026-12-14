import Foundation

/// Retains only enough raw terminal output to reconstruct a newly attached renderer.
struct BoundedTerminalTrace {
    let capacity: Int
    private var storage = [UInt8]()
    private var oldestByteIndex = 0
    private(set) var didDiscardBytes = false

    var count: Int {
        storage.count
    }

    var isEmpty: Bool {
        storage.isEmpty
    }

    /// Returns the retained suffix in the order it was received.
    var bytes: [UInt8] {
        guard storage.count == capacity, oldestByteIndex > 0 else { return storage }

        var ordered = [UInt8]()
        ordered.reserveCapacity(storage.count)
        ordered.append(contentsOf: storage[oldestByteIndex...])
        ordered.append(contentsOf: storage[..<oldestByteIndex])
        return ordered
    }

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    mutating func append(_ newBytes: ArraySlice<UInt8>) {
        guard !newBytes.isEmpty else { return }
        // Reserved on first use: each tile re-creates several of these empty after every reset.
        if storage.capacity == 0 {
            storage.reserveCapacity(min(capacity, max(64 * 1024, newBytes.count)))
        }
        if newBytes.count >= capacity {
            didDiscardBytes = didDiscardBytes || !storage.isEmpty || newBytes.count > capacity
            storage = Array(newBytes.suffix(capacity))
            oldestByteIndex = 0
            return
        }

        if storage.count + newBytes.count > capacity {
            didDiscardBytes = true
        }

        var incomingIndex = newBytes.startIndex
        if storage.count < capacity {
            let available = capacity - storage.count
            let appendCount = min(available, newBytes.count)
            let appendEnd = newBytes.index(incomingIndex, offsetBy: appendCount)
            storage.append(contentsOf: newBytes[incomingIndex ..< appendEnd])
            incomingIndex = appendEnd
        }

        while incomingIndex < newBytes.endIndex {
            storage[oldestByteIndex] = newBytes[incomingIndex]
            oldestByteIndex += 1
            if oldestByteIndex == capacity {
                oldestByteIndex = 0
            }
            incomingIndex = newBytes.index(after: incomingIndex)
        }
    }
}
