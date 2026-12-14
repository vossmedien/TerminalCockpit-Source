import CoreDomain
import Foundation
import OrchestrationFeature

/// One account in a group. Without an override the switch chooses model and effort automatically
/// on the target, the way the limit switch does; an override pins both.
struct CockpitAccountFallbackMember: Codable, Equatable, Identifiable {
    var accountID: AccountID
    var model: String?
    var reasoningEffort: String?

    var id: AccountID {
        accountID
    }

    init(accountID: AccountID, model: String? = nil, reasoningEffort: String? = nil) {
        self.accountID = accountID
        self.model = Self.normalized(model)
        self.reasoningEffort = Self.normalized(reasoningEffort)
    }

    var override: (model: String, effort: String)? {
        guard let model, let reasoningEffort else { return nil }
        return (model, reasoningEffort)
    }

    func canRun(models: [NewSessionTaskRequest.Candidate.Model]) -> Bool {
        guard let override else { return !models.isEmpty }
        return models.contains { $0.id == override.model && $0.efforts.contains(override.effort) }
    }

    private static func normalized(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Accounts that stand in for each other, in the order the user set: the next member after the
/// one at its reserve (wrapping around) with confirmed quota receives the work.
struct CockpitAccountFallbackGroup: Codable, Equatable, Identifiable {
    /// Before 19.10.2026 a group switched only at a member's reserve (often 0 %), so sessions ran
    /// into the hard limit and failed first; now they move on early, between turns.
    static let defaultSwitchThreshold = 10

    let id: UUID
    var members: [CockpitAccountFallbackMember]
    var enabled: Bool
    /// Remaining quota in percent at or below which a member hands its resting sessions on early to
    /// a member above this value. A member's own reserve still applies on top; 0 turns this off.
    var switchThresholdPercent: Int
    /// The group whose members take over once no member of this one can (user decision 30.10.2026):
    /// only at a member's hard limit or reserve, never for the early threshold switch.
    var linkedGroupID: UUID?

    var accountIDs: [AccountID] {
        members.map(\.accountID)
    }

    init(
        id: UUID = UUID(), members: [CockpitAccountFallbackMember] = [], enabled: Bool = false,
        switchThresholdPercent: Int = defaultSwitchThreshold, linkedGroupID: UUID? = nil,
    ) {
        self.id = id
        self.members = members
        self.enabled = enabled
        self.switchThresholdPercent = switchThresholdPercent
        self.linkedGroupID = linkedGroupID
    }

    /// Before 13.10.2026 a group stored only its accounts and one model for all of them.
    private enum CodingKeys: String, CodingKey {
        case id, members, enabled, accountIDs, model, reasoningEffort, switchThresholdPercent, linkedGroupID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        switchThresholdPercent = try container.decodeIfPresent(Int.self, forKey: .switchThresholdPercent)
            ?? Self.defaultSwitchThreshold
        linkedGroupID = try container.decodeIfPresent(UUID.self, forKey: .linkedGroupID)
        if let members = try container.decodeIfPresent([CockpitAccountFallbackMember].self, forKey: .members) {
            self.members = members
        } else {
            let model = try container.decodeIfPresent(String.self, forKey: .model)
            let effort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
            members = try container.decode([AccountID].self, forKey: .accountIDs).map {
                CockpitAccountFallbackMember(accountID: $0, model: model, reasoningEffort: effort)
            }
        }
    }

    /// Also writes the former fields while every member shares one override, so an older build
    /// still reads a group it could have written itself.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(members, forKey: .members)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(switchThresholdPercent, forKey: .switchThresholdPercent)
        try container.encodeIfPresent(linkedGroupID, forKey: .linkedGroupID)
        try container.encode(accountIDs, forKey: .accountIDs)
        let overrides = members.map { $0.override.map { [$0.model, $0.effort] } }
        if let first = overrides.first, let shared = first, overrides.allSatisfy({ $0 == shared }) {
            try container.encode(shared[0], forKey: .model)
            try container.encode(shared[1], forKey: .reasoningEffort)
        }
    }

    /// The first member after `source` in the group's order, wrapping around, that `isAvailable`.
    func nextTarget(after source: AccountID, isAvailable: (AccountID) -> Bool) -> CockpitAccountFallbackMember? {
        guard let index = members.firstIndex(where: { $0.accountID == source }) else { return nil }
        let rotated = members[(index + 1)...] + members[..<index]
        return rotated.first { isAvailable($0.accountID) }
    }

    mutating func move(_ accountID: AccountID, to destination: AccountID) {
        guard accountID != destination, let from = members.firstIndex(where: { $0.accountID == accountID }),
              let to = members.firstIndex(where: { $0.accountID == destination }) else { return }
        let member = members.remove(at: from)
        members.insert(member, at: to)
    }

    mutating func move(_ accountID: AccountID, by offset: Int) {
        guard let from = members.firstIndex(where: { $0.accountID == accountID }) else { return }
        let to = from + offset
        guard members.indices.contains(to) else { return }
        members.swapAt(from, to)
    }
}

enum CockpitAccountFallbackGroups {
    static let key = "cockpit.sessions.account-fallback-groups"

    static func load(_ defaults: UserDefaults = .cockpit) -> [CockpitAccountFallbackGroup] {
        guard let data = defaults.data(forKey: key),
              let groups = try? JSONDecoder().decode([CockpitAccountFallbackGroup].self, from: data),
              isValid(groups)
        else { return [] }
        return groups
    }

    @discardableResult
    static func save(_ groups: [CockpitAccountFallbackGroup], _ defaults: UserDefaults = .cockpit) -> Bool {
        guard isValid(groups), let data = try? JSONEncoder().encode(groups) else { return false }
        defaults.set(data, forKey: key)
        return true
    }

    /// A source switches at or below its reserve; only a fresh reading counts.
    static func reachedReserve(remaining: Double?, reserve: Int) -> Bool {
        remaining.map { $0 <= Double(reserve) } ?? false
    }

    /// The enabled group `accountID` belongs to.
    static func group(
        of accountID: AccountID,
        in groups: [CockpitAccountFallbackGroup],
    ) -> CockpitAccountFallbackGroup? {
        groups.first { $0.enabled && $0.accountIDs.contains(accountID) }
    }

    /// A target needs confirmed quota above its own reserve.
    static func hasRoom(remaining: Double?, reserve: Int) -> Bool {
        remaining.map { $0 > Double(reserve) } ?? false
    }

    /// An OpenCode account has no quota window the Cockpit can read. It may take over unless its own
    /// last turn hit a limit or its reserve keeps 100 % back; no invented remaining share is compared
    /// with the reserve (review correction, point 6).
    static func openCodeTargetHasRoom(reservePercent: Int?, limited: Bool) -> Bool {
        !limited && (reservePercent ?? 0) < 100
    }

    /// A member billed per use (a Claude API account) has no quota window and no reserve to prove: the group
    /// that lists it takes it in its order (user decision 27.10.2026, "Wechselgruppe … auch auf die
    /// API-Konten") unless the start admission refuses it (`admissionRefusal`, its native spend limit). Every
    /// other member needs confirmed quota above its reserve.
    static func targetHasRoom(remaining: Double?, reserve: Int, billsPerUse: Bool, admissionRefusal: String?) -> Bool {
        billsPerUse ? admissionRefusal == nil : hasRoom(remaining: remaining, reserve: reserve)
    }

    /// The members of enabled groups: the switch paths offer those billed per use too.
    static func switchMembers(_ groups: [CockpitAccountFallbackGroup]) -> Set<AccountID> {
        Set(groups.filter(\.enabled).flatMap(\.accountIDs))
    }

    static func isValid(_ groups: [CockpitAccountFallbackGroup]) -> Bool {
        guard Set(groups.map(\.id)).count == groups.count else { return false }
        var activeAccountIDs: Set<AccountID> = []
        for group in groups {
            let members = Set(group.accountIDs)
            // A pinned model always names its effort; half an override would be guessed later.
            guard members.count >= 2, members.count == group.members.count,
                  (0 ... 100).contains(group.switchThresholdPercent), group.linkedGroupID != group.id,
                  group.members.allSatisfy({ ($0.model == nil) == ($0.reasoningEffort == nil) })
            else { return false }
            if group.enabled {
                guard activeAccountIDs.isDisjoint(with: members) else { return false }
                activeAccountIDs.formUnion(members)
            }
        }
        return true
    }
}
