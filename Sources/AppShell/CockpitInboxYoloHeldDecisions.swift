import AutomationDomain
import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    typealias InboxDeskFacts = (options: [String: [String]], bodies: [String: String], owed: Set<String>)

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
