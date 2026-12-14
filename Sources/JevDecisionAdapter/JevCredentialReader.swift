import Foundation

/// Result of one credential lookup. `missing` means no item/file exists; `unavailable` means the lookup
/// timed out, was busy or protected, so the key may well exist and must not be reported as missing.
enum JevCredentialOutcome: Equatable, Sendable {
    case key(String)
    case missing
    case unavailable
}

/// Runs a synchronous credential lookup away from Jev's actor. Keychain ACL queries can block
/// indefinitely (or take ~1 s under startup load); one shared in-flight lookup serves all callers, and
/// its result is cached so a late key still benefits the next decision.
final class JevCredentialReader: @unchecked Sendable {
    /// Ceiling: a cached key is trusted for at most this long unless it is invalidated earlier: by
    /// `invalidate()` (HTTP 401) or by any `JevCredentialStore` save/remove/adoption in this process.
    static let defaultMaximumAge: Duration = .seconds(10 * 60)

    /// Local invalidations plus the store's process-wide change counter. A lookup or cached key is
    /// only valid while this is unchanged.
    struct Epoch: Equatable {
        let local: Int
        let store: Int
    }

    private struct Waiter {
        let flight: UUID
        let continuation: CheckedContinuation<JevCredentialOutcome, Never>
        let timeout: Task<Void, Never>
    }

    private let credential: @Sendable () -> JevCredentialOutcome
    private let maximumAge: Duration
    private let storeGeneration: @Sendable () -> Int
    // Concurrent so a lookup started after an invalidation is not queued behind a blocked stale one;
    // ceiling: one extra worker per invalidation or store change while a keychain read hangs.
    private let queue = DispatchQueue(
        label: "de.exampleorg.TerminalCockpit.jev-credential", qos: .utility, attributes: .concurrent,
    )
    private let lock = NSLock()
    private var localGeneration = 0
    private var inFlight: (id: UUID, epoch: Epoch)?
    private var waiters: [UUID: Waiter] = [:]
    private var cached: (key: String, at: ContinuousClock.Instant, epoch: Epoch)?

    /// The stored OpenRouter key, shared by every default client: a client built per usage cycle
    /// kept its own empty cache and read the keychain each time (1749: 6 reads in two minutes).
    static let stored = JevCredentialReader(credential: { JevCredentialStore().usageOutcome() })

    init(
        maximumAge: Duration = JevCredentialReader.defaultMaximumAge,
        storeGeneration: @escaping @Sendable () -> Int = { JevCredentialStore.changeGeneration() },
        credential: @escaping @Sendable () -> JevCredentialOutcome,
    ) {
        self.maximumAge = maximumAge
        self.storeGeneration = storeGeneration
        self.credential = credential
    }

    /// Cached key, else the shared in-flight lookup. Every caller has its own timeout and gets
    /// `unavailable` when it expires; the lookup keeps running and its key is cached for later callers.
    func read(timeout: Duration) async -> JevCredentialOutcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            let epoch = currentEpoch
            if let cached, cached.epoch == epoch, cached.at.duration(to: .now) < maximumAge {
                lock.unlock()
                continuation.resume(returning: .key(cached.key))
                return
            }
            cached = nil
            let waiterID = UUID()
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.expire(waiterID)
            }
            // Never join a lookup that started before an invalidation or store change.
            let flight = inFlight.flatMap { $0.epoch == epoch ? $0.id : nil } ?? startLookup(epoch)
            waiters[waiterID] = Waiter(flight: flight, continuation: continuation, timeout: timeoutTask)
            lock.unlock()
        }
    }

    /// Drops the cached key (HTTP 401); a running lookup is no longer joined and its result is discarded.
    func invalidate() {
        lock.lock()
        cached = nil
        localGeneration += 1
        lock.unlock()
    }
}

private extension JevCredentialReader {
    var currentEpoch: Epoch {
        Epoch(local: localGeneration, store: storeGeneration())
    }

    /// Caller holds the lock.
    func startLookup(_ epoch: Epoch) -> UUID {
        let id = UUID()
        inFlight = (id, epoch)
        queue.async { [weak self] in
            guard let self else { return }
            complete(id, epoch: epoch, outcome: credential())
        }
        return id
    }

    func expire(_ waiterID: UUID) {
        lock.lock()
        let waiter = waiters.removeValue(forKey: waiterID)
        lock.unlock()
        waiter?.continuation.resume(returning: .unavailable)
    }

    func complete(_ id: UUID, epoch: Epoch, outcome: JevCredentialOutcome) {
        lock.lock()
        if inFlight?.id == id {
            inFlight = nil
        }
        let isCurrent = epoch == currentEpoch
        // Cached even without waiters (late completion after every caller timed out), unless stale.
        if isCurrent, case let .key(key) = outcome {
            cached = (key, .now, epoch)
        }
        let finished = waiters.filter { $0.value.flight == id }
        for entry in finished {
            waiters.removeValue(forKey: entry.key)
        }
        lock.unlock()
        for waiter in finished.values {
            waiter.timeout.cancel()
            // A stale result is never delivered, not even to callers that joined before the change.
            waiter.continuation.resume(returning: isCurrent ? outcome : .unavailable)
        }
    }
}
