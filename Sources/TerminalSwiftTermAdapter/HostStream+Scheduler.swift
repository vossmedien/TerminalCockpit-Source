import Foundation

/// The scheduler's side of the stream.
extension HostStream {
    var pendingOutputBytes: Int {
        lock.withLock { pendingOutput }
    }

    var hasPendingOutputEvents: Bool {
        lock.withLock { !replayHeld && outboxHead < outbox.count }
    }

    /// Main thread: the tile queued the whole replay; live output may follow.
    @MainActor
    func releaseReplay() {
        let urgent: Bool = lock.withLock {
            replayHeld = false
            settleReplay()
            return isFocused
        }
        scheduler.requestPass(urgent: urgent)
    }

    @MainActor var outputPriority: TerminalOutputPriority {
        let priority = priorityProvider?() ?? TerminalOutputPriority()
        lock.withLock { isFocused = priority.isFocused }
        return priority
    }

    /// Main thread: one event, called by the scheduler only.
    @MainActor
    func deliverNextOutputUnit() -> Int? {
        let event: Reader.Event? = lock.withLock {
            guard !replayHeld, outboxHead < outbox.count else { return nil }
            let next = outbox[outboxHead]
            outboxHead += 1
            if outboxHead == outbox.count {
                outbox.removeAll(keepingCapacity: true)
                outboxHead = 0
            } else if outboxHead >= 64 {
                outbox.removeFirst(outboxHead)
                outboxHead = 0
            }
            if case .replay = next {
                replayHeld = true
            }
            return next
        }
        switch event {
        case let .output(chunk):
            onOutput(chunk)
            lock.withLock {
                // A detach during the callback already dropped this chunk's share.
                guard !detached else { return }
                pendingOutput -= chunk.count
                scheduler.adjustPending(by: -chunk.count)
            }
            return chunk.count
        case let .replay(bytes):
            onReplay(bytes)
            return 0
        case let .ended(status):
            lock.withLock { exitDelivered = true }
            onExit(status)
            return 0
        case nil:
            return nil
        }
    }

    /// Main thread: resumes reading once the scheduler's limits allow it.
    @MainActor
    func rebalanceReading(totalPending: Int) {
        lock.withLock {
            guard isReadingSuspended, !ended, scheduler.resumesReading(
                streamPending: pendingOutput, isFocused: isFocused, totalPending: totalPending,
            ) else { return }
            isReadingSuspended = false
            source?.resume()
        }
    }
}
