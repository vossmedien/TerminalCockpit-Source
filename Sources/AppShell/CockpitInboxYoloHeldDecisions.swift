import AutomationDomain
import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    typealias InboxDeskFacts = (options: [String: [String]], bodies: [String: String], owed: Set<String>)

    /// The inbox decisions `cockpit_inbox_decisions` lists, with the desk's options and bodies. A question YOLO
    /// answers after its owner's grace stays listed, marked `yoloHeld`: it rings for no user (W10, Pling skips it
    /// in `inboxLists`), but its owner, a worker's lead, answers it here during that grace. Left off the list, the
    /// lead never saw it and the tile's AskUserQuestion stood as an unanswerable permission (#166, #76, #147).
    static func listedDecisions(
        _ items: [InboxItem], facts: InboxDeskFacts, heldByYolo: Set<String>,
    ) -> [InboxDecisionEntry] {
        items.map { item in
            var entry = decisionEntry(
                item, answerable: facts.options[item.id] != nil, options: facts.options[item.id] ?? [],
                body: facts.bodies[item.id], owed: facts.owed.contains(item.id),
            )
            entry.yoloHeld = heldByYolo.contains(item.id) ? true : nil
            return entry
        }
    }
}
