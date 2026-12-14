import Foundation
import os

/// Which API keys the keychain holds, for the budget sources. Usage reloads run on the main
/// actor every few seconds; they read this cache, never the keychain (rule since 1187). The
/// keychain is read off the main thread at start, after a key was saved or removed in the
/// settings, and when the value is older than `maxAge`. A read that fails or hangs past its
/// deadline keeps the last known value; before the first read every key counts as absent.
@MainActor
public final class ProviderKeyPresenceCache {
    public struct Presence: Equatable, Sendable {
        public var elevenLabs: Bool
        public var openAIAdmin: Bool
        public var soniox: Bool

        public init(elevenLabs: Bool = false, openAIAdmin: Bool = false, soniox: Bool = false) {
            self.elevenLabs = elevenLabs
            self.openAIAdmin = openAIAdmin
            self.soniox = soniox
        }
    }

    public private(set) var presence = Presence()
    private let read: @Sendable () -> Presence
    private let maxAge: TimeInterval
    private let deadline: Duration
    private let now: @Sendable () -> Date
    private var readAt: Date?
    private var pending: Task<Void, Never>?

    public init(
        maxAge: TimeInterval = 300,
        deadline: Duration = .seconds(5),
        now: @escaping @Sendable () -> Date = Date.init,
        read: @escaping @Sendable () -> Presence,
    ) {
        self.maxAge = maxAge
        self.deadline = deadline
        self.now = now
        self.read = read
    }

    /// The cached value at once; a stale or missing one is refreshed behind it for the next reload.
    public func current() -> Presence {
        if pending == nil, readAt.map({ now().timeIntervalSince($0) >= maxAge }) ?? true {
            pending = Task { await self.readOffMain() }
        }
        return presence
    }

    /// Reads now, e.g. right after a key was saved, so the following reload shows it.
    public func refresh() async {
        if let pending {
            await pending.value
        }
        let task = Task { await self.readOffMain() }
        pending = task
        await task.value
    }

    private func readOffMain() async {
        defer { pending = nil }
        let read = read
        let deadline = deadline
        let value = await withCheckedContinuation { (continuation: CheckedContinuation<Presence?, Never>) in
            let once = ResumeOnce(continuation)
            Task.detached(priority: .utility) { once.resume(read()) }
            Task.detached {
                try? await Task.sleep(for: deadline)
                once.resume(nil)
            }
        }
        guard let value else { return }
        presence = value
        readAt = now()
    }
}

/// Resumes a continuation with the first of a keychain read and its deadline.
private final class ResumeOnce: Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<ProviderKeyPresenceCache.Presence?, Never>?>

    init(_ continuation: CheckedContinuation<ProviderKeyPresenceCache.Presence?, Never>) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
    }

    func resume(_ value: ProviderKeyPresenceCache.Presence?) {
        continuation.withLock { pending in
            pending?.resume(returning: value)
            pending = nil
        }
    }
}
