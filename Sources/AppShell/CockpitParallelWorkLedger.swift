import CockpitInboxFeature
import CryptoKit
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// What each pair of sessions was already told about the other, kept in the user defaults: a
/// restart must not repeat a notice, and every repeat costs both sessions a model turn.
struct ParallelWorkLedger {
    struct Entry: Codable, Equatable {
        var fingerprint: String
        var at: Date
    }

    private struct LegacyEntry: Codable {
        var files: Set<String>
        var at: Date
    }

    private static let decodeCache = DecodeCache()

    static let key = "cockpit.parallel-work.reported"
    static let quietPeriod: TimeInterval = 60 * 60
    /// Pairs not heard of for a week are dropped.
    static let retention: TimeInterval = 7 * 24 * 60 * 60
    /// UserDefaults rejects individual values of four megabytes. This ledger is only a notice
    /// throttle, so never decode an unbounded legacy value while the app is running.
    static let maximumPersistedBytes = 512 * 1024
    static let maximumEntries = 1024

    let defaults: UserDefaults
    var calendar = Calendar.current

    var entries: [String: Entry] {
        // Recheck the persisted bytes on every read, including writes from other windows.
        Self.decodeCache.entries(for: defaults.data(forKey: Self.key))
    }

    /// A shared checkout is named once a day: the files of one checkout are the same for both
    /// sessions, so they say nothing new. Separate checkouts hear about a changed file set at most
    /// once an hour.
    func admits(_ overlap: ParallelWorkOverlap, key: String, now: Date = Date()) -> Bool {
        guard let last = entries[key] else { return true }
        if overlap.sharesCheckout {
            return !calendar.isDate(last.at, inSameDayAs: now)
        }
        return last.fingerprint != Self.fingerprint(of: overlap.files)
            && now.timeIntervalSince(last.at) >= Self.quietPeriod
    }

    func record(_ overlap: ParallelWorkOverlap, key: String, now: Date = Date()) {
        var stored = entries.filter { now.timeIntervalSince($0.value.at) < Self.retention }
        stored[key] = .init(fingerprint: Self.fingerprint(of: overlap.files), at: now)
        stored = Dictionary(uniqueKeysWithValues: stored.sorted { $0.value.at > $1.value.at }
            .prefix(Self.maximumEntries).map { ($0.key, $0.value) })
        guard let data = try? JSONEncoder().encode(stored), data.count <= Self.maximumPersistedBytes else { return }
        defaults.set(data, forKey: Self.key)
    }

    private static func fingerprint(of files: [String]) -> String {
        SHA256.hash(data: Data(files.sorted().joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Retains only the latest byte/value snapshot; equal bytes decode identically across suites.
    private final class DecodeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var decoded: [String: Entry] = [:]

        func entries(for currentData: Data?) -> [String: Entry] {
            lock.withLock {
                guard let currentData, currentData.count <= ParallelWorkLedger.maximumPersistedBytes else {
                    data = nil
                    decoded = [:]
                    return decoded
                }
                guard currentData != data else { return decoded }
                decoded = Self.decode(currentData)
                data = currentData
                return decoded
            }
        }

        private static func decode(_ data: Data) -> [String: Entry] {
            if let entries = try? JSONDecoder().decode([String: Entry].self, from: data) {
                return entries
            }
            return (try? JSONDecoder().decode([String: LegacyEntry].self, from: data))?.mapValues {
                .init(fingerprint: ParallelWorkLedger.fingerprint(of: Array($0.files)), at: $0.at)
            } ?? [:]
        }
    }
}
