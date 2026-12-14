import CockpitInboxFeature
import Foundation
import ReleaseChannelFeature

/// The last decoded value of one user-defaults key per defaults suite, decoded again only when its
/// bytes changed. Session walks in the root body and the loop decoded the same JSON per tile (sample
/// of build 1603: `CockpitClaudeGoalWaits.all` ~1.5 %, `CockpitProviderOrigins.all` ~0.6 % of the
/// main thread). The bytes are still read on every call, so another writer of the key is seen at once.
/// Only immutable value copies leave the lock; usable off the main actor.
final class DefaultsDecodeCache<Value: Decodable>: @unchecked Sendable {
    private struct Entry {
        // A cached defaults identity stays alive until its entry is replaced.
        let defaults: UserDefaults
        let data: Data
        let value: Value
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var decoded = 0

    /// How often the bytes were decoded rather than served from the cache, for tests.
    var decodes: Int {
        lock.withLock { decoded }
    }

    /// The decoded value of `data`, or `nil` when it does not decode.
    func value(_ data: Data, defaults: UserDefaults, decode: (Data) throws -> Value) -> Value? {
        lock.withLock {
            if let entry = entries.first(where: { $0.defaults === defaults }), entry.data == data {
                return entry.value
            }
            decoded += 1
            guard let value = try? decode(data) else { return nil }
            entries.removeAll { $0.defaults === defaults }
            entries.append(Entry(defaults: defaults, data: data, value: value))
            // Tests use their own suites; the app uses `.standard`.
            if entries.count > 8 {
                entries.removeFirst()
            }
            return value
        }
    }
}
