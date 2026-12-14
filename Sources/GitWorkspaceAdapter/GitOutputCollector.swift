import Foundation

/// Drains even after the display limit, so Git cannot block on a full pipe.
final class GitOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private let handle: FileHandle
    private var bytes = Data()
    private var truncated = false
    private var completed = false
    private var reading = false

    init(handle: FileHandle, limit: Int) {
        self.handle = handle
        // `availableData` returns what the readable event announced; a counted read would block
        // the monitoring queue until 64 KiB or EOF and stall every reader behind it. Like the other
        // readability handlers here, a read error raises; on a pipe it only follows a closed descriptor.
        handle.readabilityHandler = { [self] handle in
            let proceed = lock.withLock {
                guard !completed else { return false }
                reading = true
                return true
            }
            guard proceed else { return }
            let chunk = handle.availableData
            let abandoned = lock.withLock {
                reading = false
                guard !completed else { return true }
                let available = max(0, limit - bytes.count)
                bytes.append(chunk.prefix(available))
                truncated = truncated || chunk.count > available
                return false
            }
            // A timeout during this read left the close to this handler.
            if abandoned {
                return close(handle)
            }
            if chunk.isEmpty {
                finish(handle)
            }
        }
    }

    /// Bytes kept so far; lets callers observe progress before EOF.
    var receivedByteCount: Int {
        lock.withLock { bytes.count }
    }

    private func finish(_ handle: FileHandle) {
        let first = lock.withLock {
            guard !completed else { return false }
            completed = true
            return true
        }
        guard first else { return }
        close(handle)
        finished.signal()
    }

    private func close(_ handle: FileHandle) {
        handle.readabilityHandler = nil
        try? handle.close()
    }

    /// Nil when EOF does not arrive within a second, e.g. a grandchild of Git still holds the write end.
    /// The read end is then closed here, not with the last reference to the pipe (TC#120); a read in
    /// progress closes it itself, so it never meets a closed descriptor.
    func result() -> (data: Data, truncated: Bool)? {
        guard finished.wait(timeout: .now() + 1) == .success else {
            let closeNow = lock.withLock {
                guard !completed else { return false }
                completed = true
                return !reading
            }
            if closeNow {
                close(handle)
            }
            return nil
        }
        return lock.withLock { (bytes, truncated) }
    }
}
