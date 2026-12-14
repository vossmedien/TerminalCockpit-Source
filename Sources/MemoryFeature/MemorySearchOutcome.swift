import Foundation

/// What a search found: the capped page plus how much the cap left out. A caller that reads only
/// `matches` would otherwise mistake a clipped result for a complete one.
public struct MemorySearchOutcome: Codable, Equatable, Sendable {
    public let matches: [MemorySearchMatch]
    public let totalMatches: Int
    /// Matches absent from this page; with a non-zero `offset` the earlier page counts as well.
    public let omittedCount: Int
    /// More matches exist than this page shows. Independent of how far the scan itself got.
    public let truncated: Bool
    /// The scan stopped at its file, byte or collection ceiling, so `totalMatches` is only a lower
    /// bound and matches beyond the ceiling cannot be reached by any page.
    public let budgetExhausted: Bool
    /// Files the scan actually reached inside its budget; a small number can mean an early stop.
    public let inspectedFiles: Int

    public init(
        matches: [MemorySearchMatch],
        totalMatches: Int,
        inspectedFiles: Int,
        budgetExhausted: Bool = false,
    ) {
        let total = max(totalMatches, matches.count)
        self.matches = matches
        self.totalMatches = total
        omittedCount = total - matches.count
        truncated = omittedCount > 0
        self.budgetExhausted = budgetExhausted
        self.inspectedFiles = inspectedFiles
    }
}
