import Foundation

/// Reads a budget key on its own thread with a deadline. A keychain query can block for as long
/// as a system dialog stays open; the usage refresh then goes on without that provider, and one
/// stuck query per keychain entry is the most that ever waits.
public enum ProviderBudgetKeyReader {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var inFlight: Set<String> = []
    /// A read key stays valid for five minutes; saves and removals invalidate it immediately.
    private nonisolated(unsafe) static var cache: [String: (value: String, expires: Date)] = [:]
    private static let maxAge: TimeInterval = 300

    public static func read(_ keychain: ProviderBudgetKeychain, timeout: Duration = .seconds(2)) async -> String? {
        await read(id: keychain.service + "|" + keychain.account, timeout: timeout) { keychain.key() }
    }

    static func read(id: String, timeout: Duration, query: @escaping @Sendable () -> String?) async -> String? {
        if let cached = lock.withLock({ cache[id] }), cached.expires > Date() {
            return cached.value
        }
        guard begin(id) else { return nil }
        let result = Once()
        let value: String? = await withCheckedContinuation { continuation in
            result.continuation = continuation
            DispatchQueue.global(qos: .utility).async {
                let key = query()
                end(id)
                result.resume(key)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds(timeout)) {
                result.resume(nil)
            }
        }
        if let value {
            lock.withLock { cache[id] = (value, Date().addingTimeInterval(maxAge)) }
        }
        return value
    }

    static func invalidate(id: String) {
        _ = lock.withLock { cache.removeValue(forKey: id) }
    }

    private static func begin(_ id: String) -> Bool {
        lock.withLock { inFlight.insert(id).inserted }
    }

    private static func end(_ id: String) {
        _ = lock.withLock { inFlight.remove(id) }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The first of the answer and the deadline wins; the other is dropped.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        var continuation: CheckedContinuation<String?, Never>?

        func resume(_ value: String?) {
            let pending = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: value)
        }
    }
}
