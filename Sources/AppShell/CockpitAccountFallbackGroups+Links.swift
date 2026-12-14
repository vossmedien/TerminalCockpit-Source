import CoreDomain
import Foundation

/// Linked switch groups (user decision 30.10.2026): once no member of a session's group can take it at
/// its hard limit or reserve, the members of the linked groups are tried in chain order. A session stays
/// on the group it moved to; it switches again only by that group's own rules and link.
extension CockpitAccountFallbackGroups {
    /// The enabled groups linked after `group`, in chain order, each once. A missing or disabled group ends
    /// the chain; a loop back to an earlier group stops there.
    static func linkedChain(
        after group: CockpitAccountFallbackGroup, in groups: [CockpitAccountFallbackGroup],
    ) -> [CockpitAccountFallbackGroup] {
        var chain: [CockpitAccountFallbackGroup] = []
        var visited: Set<UUID> = [group.id]
        var next = group.linkedGroupID
        while let id = next, visited.insert(id).inserted,
              let linked = groups.first(where: { $0.id == id && $0.enabled }) {
            chain.append(linked)
            next = linked.linkedGroupID
        }
        return chain
    }

    /// The member that takes over from `source`: its own group in the group's order first; only when
    /// `followsLinks` (hard limit or reserve, not the early switch) and none there can, the linked groups'
    /// members in chain and member order. `canTake` judges a member by the rules of the group it is in.
    static func failoverTarget(
        after source: AccountID, in groups: [CockpitAccountFallbackGroup], followsLinks: Bool,
        canTake: (AccountID, CockpitAccountFallbackGroup) -> Bool,
    ) -> (member: CockpitAccountFallbackMember, group: CockpitAccountFallbackGroup)? {
        guard let own = group(of: source, in: groups) else { return nil }
        if let member = own.nextTarget(after: source, isAvailable: { canTake($0, own) }) {
            return (member, own)
        }
        guard followsLinks else { return nil }
        for linked in linkedChain(after: own, in: groups) {
            if let member = linked.members.first(where: { $0.accountID != source && canTake($0.accountID, linked) }) {
                return (member, linked)
            }
        }
        return nil
    }

    /// The group in `source`'s chain (its own first) that lists `accountID`, for that member's override.
    static func member(
        _ accountID: AccountID, reachableFrom source: AccountID, in groups: [CockpitAccountFallbackGroup],
    ) -> (member: CockpitAccountFallbackMember, group: CockpitAccountFallbackGroup)? {
        guard let own = group(of: source, in: groups) else { return nil }
        for candidate in [own] + linkedChain(after: own, in: groups) {
            if let member = candidate.members.first(where: { $0.accountID == accountID }) {
                return (member, candidate)
            }
        }
        return nil
    }
}
