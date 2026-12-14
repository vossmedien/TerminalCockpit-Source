import AutomationDomain
import Foundation

/// Live decision metadata handed into `InboxView` by AppShell (TC#226 / TC#235): short numbers `Q<n>`,
/// blocking-impact counts per inbox event ID and the open waiting total for „N warten auf dich“.
public struct InboxDecisionOverlay: Equatable, Sendable {
    public var shortIDs: [String: String]
    public var blockedCounts: [String: Int]
    public var waitingCount: Int?

    public init(
        shortIDs: [String: String] = [:],
        blockedCounts: [String: Int] = [:],
        waitingCount: Int? = nil,
    ) {
        self.shortIDs = shortIDs
        self.blockedCounts = blockedCounts
        self.waitingCount = waitingCount
    }

    /// Sorts inbox items descending by blocking impact, waiting entries first, preserving input order on ties.
    public static func sortByImpact(_ items: [InboxItem], blockedCounts: [String: Int]) -> [InboxItem] {
        items.enumerated().sorted { lhs, rhs in
            let leftImpact = blockedCounts[lhs.element.id] ?? 0
            let rightImpact = blockedCounts[rhs.element.id] ?? 0
            if leftImpact != rightImpact {
                return leftImpact > rightImpact
            }
            let leftWaiting = lhs.element.event.status == .waiting
            let rightWaiting = rhs.element.event.status == .waiting
            if leftWaiting != rightWaiting {
                return leftWaiting
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Uses the published open-set count when supplied, otherwise counts visible waiting items on the page.
    public static func waitingCount(in items: [InboxItem], override: Int?, now: Date = Date()) -> Int {
        if let override {
            return max(0, override)
        }
        return items.count { $0.event.status == .waiting && !$0.disposition.suppressesAttention(at: now) }
    }

    /// Compact German label for a positive blocking count; nil for zero.
    public static func impactLabel(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "1 Auftrag" : "\(count) Aufträge"
    }
}
