import Diagnostics
import Foundation

@MainActor
enum VoiceDispatchLedgerPrivacy {
    nonisolated static let ledgerKey = "cockpit.voice.dispatch-ledger"
    nonisolated static let companionLedgerKey = "cockpit.companion.voice-requests"
    nonisolated static let seenKey = "cockpit.voice.dispatch-ledger.first-seen"
    nonisolated static let lifetime: TimeInterval = 24 * 60 * 60

    /// Both ledgers' JSON is `[id, entry, id, entry, …]` (a dictionary keyed by UUID).
    static func sanitize(defaults: UserDefaults = .cockpit, now: Date = Date()) {
        apply(sweep(defaults: defaults, now: now), defaults: defaults, now: now)
    }

    static func sanitizeDetached(defaults: UserDefaults = .cockpit, now: Date = Date()) async {
        // UserDefaults is documented thread-safe; the SDK does not mark it Sendable.
        nonisolated(unsafe) let shared = defaults
        let read = await Task.detached(priority: .utility) { sweep(defaults: shared, now: now) }.value
        apply(read, defaults: defaults, now: now)
    }

    /// One read of a ledger and what the sweep would store for it.
    struct Sweep: Sendable {
        struct Ledger: Sendable {
            let read: Data
            let cleaned: Data?
            let kept: Int
        }

        var ledger: Ledger?
        var seenRead: [String: Double]?
        var seen: [String: Double] = [:]
        var companion: Ledger?
    }

    nonisolated static func sweep(defaults: UserDefaults, now: Date) -> Sweep {
        var sweep = Sweep()
        if case let (data, entries)? = pairs(defaults, ledgerKey) {
            sweep.seenRead = defaults.dictionary(forKey: seenKey) as? [String: Double]
            var seen = sweep.seenRead ?? [:]
            sweep.ledger = ledger(data, sanitized(entries, seen: &seen, now: now))
            sweep.seen = seen
        }
        if case let (data, entries)? = pairs(defaults, companionLedgerKey) {
            var unused: [String: Double] = [:]
            sweep.companion = ledger(data, sanitized(entries, seen: &unused, now: now, expires: false))
        }
        return sweep
    }

    static func apply(_ sweep: Sweep, defaults: UserDefaults, now: Date) {
        if let read = sweep.ledger {
            if defaults.data(forKey: ledgerKey) == read.read,
               defaults.dictionary(forKey: seenKey) as? [String: Double] == sweep.seenRead {
                defaults.set(sweep.seen, forKey: seenKey)
                store(read, defaults, ledgerKey)
            } else if case let (_, entries)? = pairs(defaults, ledgerKey) {
                var seen = defaults.dictionary(forKey: seenKey) as? [String: Double] ?? [:]
                let result = ledger(Data(), sanitized(entries, seen: &seen, now: now))
                defaults.set(seen, forKey: seenKey)
                store(result, defaults, ledgerKey)
            }
        }
        if let companion = sweep.companion {
            if defaults.data(forKey: companionLedgerKey) == companion.read {
                store(companion, defaults, companionLedgerKey)
            } else if case let (_, entries)? = pairs(defaults, companionLedgerKey) {
                var unused: [String: Double] = [:]
                let result = ledger(Data(), sanitized(entries, seen: &unused, now: now, expires: false))
                store(result, defaults, companionLedgerKey)
            }
        }
    }

    private nonisolated static func pairs(_ defaults: UserDefaults, _ key: String) -> (Data, [Any])? {
        guard let data = defaults.data(forKey: key),
              let pairs = try? JSONSerialization.jsonObject(with: data) as? [Any], pairs.count.isMultiple(of: 2)
        else { return nil }
        return (data, pairs)
    }

    private nonisolated static func ledger(_ read: Data, _ result: (pairs: [Any], changed: Bool)) -> Sweep.Ledger {
        let cleaned = result.changed ? try? JSONSerialization.data(withJSONObject: result.pairs) : nil
        return .init(read: read, cleaned: cleaned, kept: result.pairs.count / 2)
    }

    private static func store(_ ledger: Sweep.Ledger, _ defaults: UserDefaults, _ key: String) {
        guard let cleaned = ledger.cleaned else { return }
        defaults.set(cleaned, forKey: key)
        CockpitOrchestrationLog.logger.notice("\(key, privacy: .public) cleaned: \(ledger.kept) entries kept")
    }

    /// `expires` false: redacted only, no entry goes.
    nonisolated static func sanitized(
        _ pairs: [Any], seen: inout [String: Double], now: Date, expires: Bool = true,
    ) -> (pairs: [Any], changed: Bool) {
        let redactor = SensitiveValueRedactor()
        var kept: [Any] = []
        var changed = false
        var ids = Set<String>()
        for index in stride(from: 0, to: pairs.count, by: 2) {
            guard let id = pairs[index] as? String, var entry = pairs[index + 1] as? [String: Any] else {
                kept += [pairs[index], pairs[index + 1]]
                continue
            }
            let firstSeen = seen[id] ?? now.timeIntervalSince1970
            seen[id] = firstSeen
            if expires, now.timeIntervalSince1970 - firstSeen >= lifetime {
                changed = true
                continue
            }
            ids.insert(id)
            for part in ["request", "reply"] {
                guard var value = entry[part] as? [String: Any], let text = value["text"] as? String else { continue }
                let clean = redactor.redactSecrets(text)
                guard clean != text else { continue }
                value["text"] = clean
                entry[part] = value
                changed = true
            }
            kept += [id, entry]
        }
        seen = seen.filter { ids.contains($0.key) }
        return (kept, changed)
    }
}
