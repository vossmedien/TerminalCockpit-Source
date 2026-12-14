import CoreDomain
import Foundation

/// TC#364: the board's memory of "Umgesetzt" per ticket, so a hand reset holds against the automation. Each board
/// listing is observed: an item seen in "Umgesetzt" (or written there) and later listed back in work with a newer
/// revision was reset by a person; its candidate is held, so neither `markImplemented` nor the label alignment
/// (TC#250) takes it back to "Umgesetzt". Only a new candidate with a declared completion may. Pure and Codable; the
/// app keeps it in a file (`Sources/AppShell/CockpitBoardDeliveredStage.swift`).
///
/// Revisions are the adapter's `issueUpdatedAt|projectItemUpdatedAt` ISO stamps; a reset is read from the project
/// item's part alone (`columnStamp`), which a column move changes and the cockpit's own comments and label writes
/// do not, so a listing older than the recorded state is never read as a reset. Ceiling: a reset made before this
/// ledger first saw the ticket in "Umgesetzt" is unknown to it; the next reset is caught. Closed tickets leave it.
public struct BoardImplementedLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// The item's revision while it is known to stand in "Umgesetzt"; nil otherwise.
        public var deliveredRevision: String?
        /// The candidate it stood there with.
        public var deliveredCandidate: String?
        /// Candidates a hand reset took back, newest last.
        public var heldCandidates: [String] = []
        /// A reset whose candidate was unknown: the first candidate the slot judges afterwards is held, as long as
        /// the binding of the reset (`resetDelegation`) still holds; a new delegation's work is never held by it.
        public var holdNextCandidate = false
        public var resetDelegation: String?
        /// A reset left label `umgesetzt` behind: the alignment drops it once instead of moving the column back.
        public var dropsLabel = false
        /// Candidates whose partial-progress comment is written, newest last.
        public var progressNoted: [String] = []
    }

    public private(set) var entries: [String: Entry]
    /// Kept per ticket, so a long-lived ticket's lists stay small.
    static let keptCandidates = 8
    /// The columns a reset takes an item to; any other column after "Umgesetzt" is no reset.
    static let resetColumns: Set<BoardColumn> = [.eingang, .zugeordnet, .briefing, .bereit, .inArbeit, .abnahme]

    public init(entries: [String: Entry] = [:]) {
        self.entries = entries
    }

    static func key(_ reference: BoardIssueReference) -> String {
        reference.text.lowercased()
    }

    public func entry(_ reference: BoardIssueReference) -> Entry? {
        entries[Self.key(reference)]
    }

    /// Reads one board listing; returns whether anything changed.
    @discardableResult
    public mutating func observe(_ items: [BoardItem]) -> Bool {
        let before = entries
        for item in items {
            let key = Self.key(item.reference)
            guard !item.isClosed else {
                entries[key] = nil
                continue
            }
            guard var entry = entries[key] ?? (item.column == .umgesetzt ? Entry() : nil) else { continue }
            if item.column == .umgesetzt {
                entry.deliveredRevision = item.revision
                entry.deliveredCandidate = item.candidate ?? entry.deliveredCandidate
                entry.dropsLabel = false
                entry.holdNextCandidate = false
            } else if let revision = entry.deliveredRevision {
                guard Self.columnStamp(item.revision) > Self.columnStamp(revision) else { continue }
                entry.deliveredRevision = nil
                if Self.resetColumns.contains(item.column) {
                    let held = [entry.deliveredCandidate, item.candidate].compactMap(\.self).filter { !$0.isEmpty }
                    entry.heldCandidates = Self.appending(held, to: entry.heldCandidates)
                    entry.holdNextCandidate = held.isEmpty
                    entry.resetDelegation = item.binding?.delegationID
                    entry.dropsLabel = item.isDelivered
                }
            } else if entry.dropsLabel, !item.isDelivered {
                entry.dropsLabel = false // the label is gone already: a later one is a lead's TC#250 move
            } else if entry.holdNextCandidate, item.binding?.delegationID != entry.resetDelegation {
                entry.holdNextCandidate = false // a new delegation took the ticket on
            }
            entries[key] = entry
        }
        return entries != before
    }

    /// The cockpit itself wrote `written` into "Umgesetzt".
    public mutating func recordImplemented(_ written: BoardItem) {
        var entry = entries[Self.key(written.reference)] ?? Entry()
        entry.deliveredRevision = written.revision
        entry.deliveredCandidate = written.candidate
        entry.dropsLabel = false
        entries[Self.key(written.reference)] = entry
    }

    /// The project item's part of a revision (`issueUpdatedAt|projectItemUpdatedAt`); the whole text otherwise.
    static func columnStamp(_ revision: String) -> Substring {
        revision.split(separator: "|", omittingEmptySubsequences: false).last ?? Substring(revision)
    }

    public func isHeld(_ reference: BoardIssueReference, candidate: String) -> Bool {
        guard let entry = entry(reference) else { return false }
        return entry.holdNextCandidate || entry.heldCandidates.contains(candidate)
    }

    /// Resolves a reset of unknown candidate to the first candidate judged after it.
    public mutating func holdIfPending(_ reference: BoardIssueReference, candidate: String?) {
        guard var entry = entry(reference), entry.holdNextCandidate, let candidate, !candidate.isEmpty else { return }
        entry.holdNextCandidate = false
        entry.heldCandidates = Self.appending([candidate], to: entry.heldCandidates)
        entries[Self.key(reference)] = entry
    }

    public func hasNotedProgress(_ reference: BoardIssueReference, candidate: String) -> Bool {
        entry(reference)?.progressNoted.contains(candidate) == true
    }

    public mutating func noteProgress(_ reference: BoardIssueReference, candidate: String) {
        var entry = entry(reference) ?? Entry()
        entry.progressNoted = Self.appending([candidate], to: entry.progressNoted)
        entries[Self.key(reference)] = entry
    }

    /// The alignment should remove the leftover label instead of moving the item (TC#250 after a reset).
    public func dropsLabel(_ item: BoardItem) -> Bool {
        item.isDelivered && Self.resetColumns.contains(item.column) && entry(item.reference)?.dropsLabel == true
    }

    public mutating func labelDropped(_ reference: BoardIssueReference) {
        guard var entry = entry(reference) else { return }
        entry.dropsLabel = false
        entries[Self.key(reference)] = entry
    }

    private static func appending(_ values: [String], to list: [String]) -> [String] {
        Array((list.filter { !values.contains($0) } + values).suffix(keptCandidates))
    }
}
