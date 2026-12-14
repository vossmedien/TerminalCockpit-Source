import Foundation
import Synchronization

/// Wall time each question-loop slot spent per run, summed per slot (TC#81). `CockpitPerformanceLog` appends
/// the window's most expensive slots to its `perf-rates` line, which orders the slots by measured cost and
/// shows the effect of leases and the adaptive pause. Content-free: slot names only.
enum CockpitSlotTimings {
    /// How many slots the `perf-rates` field names, most expensive first.
    static let reported = 8

    private struct State {
        var totals: [String: Int] = [:]
        var reportedTotals: [String: Int] = [:]
    }

    private static let state = Mutex(State())

    /// Records one finished run; a numbered slot (`delegation-<id>`, typing slots) counts under its family.
    static func record(_ name: String, milliseconds: Int) {
        let family = Self.family(name)
        state.withLock { $0.totals[family, default: 0] += max(milliseconds, 0) }
    }

    /// `loop.slotMs=delegations:1234,claude:800` for the window since the last call; empty without runs.
    static func windowField() -> String {
        let window = state.withLock { current -> [String: Int] in
            defer { current.reportedTotals = current.totals }
            return current.totals.reduce(into: [:]) { result, entry in
                let delta = entry.value - (current.reportedTotals[entry.key] ?? 0)
                if delta > 0 {
                    result[entry.key] = delta
                }
            }
        }
        return field(window)
    }

    static func field(_ window: [String: Int]) -> String {
        let top = window.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(reported)
        guard !top.isEmpty else { return "" }
        return " loop.slotMs=" + top.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    /// Per-request slot names collapse to their family so the field stays bounded.
    static func family(_ name: String) -> String {
        for prefix in ["delegation-", "claude-type-"] where name.hasPrefix(prefix) {
            // Request and session IDs carry digits; the fixed `delegation-housekeeping` etc. do not.
            if name.dropFirst(prefix.count).contains(where: \.isNumber) {
                return prefix + "*"
            }
        }
        return name
    }
}
