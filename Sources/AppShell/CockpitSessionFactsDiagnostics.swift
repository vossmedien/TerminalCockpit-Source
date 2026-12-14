import CoreDomain
import Foundation

/// Hits and misses of `CockpitSessionFactsStore` per reason, logged every ten minutes: the hit rate
/// shows whether equal writes or a volatile path keep invalidating the store (ADR 0046).
struct CockpitSessionFactsCounts {
    static let interval: Duration = .seconds(600)

    private(set) var values: [CockpitSessionFactsStore.Outcome: Int] = [:]
    private var since = ContinuousClock.now

    mutating func note(_ outcome: CockpitSessionFactsStore.Outcome) {
        values[outcome, default: 0] += 1
        let now = ContinuousClock.now
        guard now - since >= Self.interval else { return }
        let line = CockpitSessionFactsStore.Outcome.allCases
            .map { "\($0.rawValue) \(values[$0] ?? 0)" }.joined(separator: ", ")
        CockpitOrchestrationLog.logger.notice("session facts store: \(line, privacy: .public)")
        values = [:]
        since = now
    }
}

/// The store's shadow check: always in DEBUG builds and tests, in a release build with the launch
/// argument `-CockpitFactsShadowCheck YES` (the perf lab). A difference is a missing input: it needs
/// tracking, a bump in `CockpitSessionFactsInputs` or `CockpitFactsClock.within`.
enum CockpitSessionFactsShadow {
    static let defaultsKey = "CockpitFactsShadowCheck"

    static var isEnabled: Bool {
        #if DEBUG
            return true
        #else
            return UserDefaults.cockpit.bool(forKey: defaultsKey)
        #endif
    }

    static func report(stored: CockpitSessionPresentationFacts, fresh: CockpitSessionPresentationFacts, age: Double) {
        let found = differences(stored, fresh)
        for (session, field) in found.prefix(8) {
            CockpitOrchestrationLog.logger.error("""
            session facts shadow mismatch: session \(session.rawValue.uuidString, privacy: .public) \
            field \(field, privacy: .public) age \(age, privacy: .public) s
            """)
        }
    }

    /// Session and field of each difference; signals name their own fields.
    static func differences(
        _ stored: CockpitSessionPresentationFacts, _ fresh: CockpitSessionPresentationFacts,
    ) -> [(SessionID, String)] {
        var result: [(SessionID, String)] = []
        for id in Set(stored.signals.keys).union(fresh.signals.keys) {
            result += fields(stored.signals[id], fresh.signals[id]).map { (id, "signals.\($0)") }
        }
        for id in Set(stored.statuses.keys).union(fresh.statuses.keys) where stored.statuses[id] != fresh.statuses[id] {
            result.append((id, "statuses"))
        }
        for id in Set(stored.background.keys).union(fresh.background.keys)
            where stored.background[id] != fresh.background[id] {
            result.append((id, "background"))
        }
        for id in Set(stored.subagents.keys).union(fresh.subagents.keys)
            where stored.subagents[id] != fresh.subagents[id] {
            result.append((id, "subagents"))
        }
        return result
    }

    private static func fields(_ stored: SessionStatus.Signals?, _ fresh: SessionStatus.Signals?) -> [String] {
        guard stored != fresh else { return [] }
        guard let stored, let fresh else { return ["presence"] }
        let old = Mirror(reflecting: stored).children, new = Mirror(reflecting: fresh).children
        return zip(old, new).compactMap { lhs, rhs in
            String(describing: lhs.value) == String(describing: rhs.value) ? nil : lhs.label ?? "?"
        }
    }
}
