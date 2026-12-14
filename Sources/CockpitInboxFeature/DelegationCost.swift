import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

public extension ExternalDelegationReceipt {
    /// What the worker's session cost, as its CLI recorded it, and how the lead judged the result
    /// (D5). Measured when the report arrives; the lead's decision follows. Numbers only.
    struct Cost: Codable, Equatable, Sendable {
        /// The worker rules a session started with: the compact worker profile (D2) or the global rules.
        public enum ContextProfile: String, Codable, Sendable {
            case slim, global
        }

        /// Nil when the report came but the worker's token record could not be read.
        public var usage: TokenUsage?
        /// Actual provider charge, not an API-price estimate for a subscription.
        public var costUSD: Double?
        /// Separately reported reasoning tokens, already included in usage.output.
        public var reasoningTokens: Int?
        /// The model that answered last according to the CLI record.
        public var model: String?
        /// User inputs to the worker session (brief, goal continuations, corrections).
        public var turns: Int?
        /// From the worker's start to its report.
        public var wallSeconds: Int?
        public var contextProfile: ContextProfile?
        /// The lead's latest decision on the report (`accepted`, `changesRequested`, `externalDeliveryGate`).
        public var leadDecision: String?
        /// How often the lead asked for changes on this report.
        public var correctionRounds: Int?
        /// The lead's measured review cost of this delegation; nil when no CLI record covered it.
        public var reviewCostUSD: Double?
        public var reviewTokens: Int?
        /// The worker's branch reached the project's main line (the Cockpit's existing acceptance signal).
        public var merged: Bool?
        public var measuredAt: Date

        public init(
            usage: TokenUsage?, model: String?, turns: Int?, wallSeconds: Int?, contextProfile: ContextProfile?,
            costUSD: Double? = nil, reasoningTokens: Int? = nil,
            measuredAt: Date = Date(),
        ) {
            self.usage = usage
            self.costUSD = costUSD
            self.reasoningTokens = reasoningTokens
            self.model = model
            self.turns = turns
            self.wallSeconds = wallSeconds
            self.contextProfile = contextProfile
            self.measuredAt = measuredAt
        }
    }
}

public extension ExternalDelegationReceipt.Cost {
    /// OpenCode 1.x's public export. Output includes separately reported reasoning; no missing
    /// token component or wrong session can become a measured zero. No filesystem/process work.
    static func openCode(export data: Data, sessionID: String, wallSeconds: Int?) -> Self? {
        guard let export = try? JSONDecoder().decode(OpenCodeCostExport.self, from: data),
              export.info.id == sessionID else { return nil }
        let messages = Dictionary(export.messages.map { ($0.info.id, $0.info) }, uniquingKeysWith: { _, last in last })
        let assistants = messages.values.filter { $0.role == "assistant" }
        guard !assistants.isEmpty,
              let last = export.messages.last(where: { $0.info.role == "assistant" })?.info,
              let provider = last.providerID, let model = last.modelID else { return nil }
        var usage = TokenUsage.zero, reasoning = 0
        for message in assistants {
            guard let tokens = message.tokens,
                  [tokens.input, tokens.output, tokens.reasoning, tokens.cache.read, tokens.cache.write]
                  .allSatisfy({ $0 >= 0 }) else { return nil }
            usage += TokenUsage(
                input: tokens.input, cachedInput: tokens.cache.read, cacheWrite: tokens.cache.write,
                output: tokens.output + tokens.reasoning,
            )
            reasoning += tokens.reasoning
        }
        let charges = assistants.compactMap(\.cost)
        return Self(
            usage: usage, model: provider + "/" + model,
            turns: messages.values.count(where: { $0.role == "user" }), wallSeconds: wallSeconds,
            contextProfile: nil, costUSD: charges.count == assistants.count ? charges.reduce(0, +) : nil,
            reasoningTokens: reasoning,
        )
    }
}

private struct OpenCodeCostExport: Decodable {
    struct Identity: Decodable { let id: String }
    struct Tokens: Decodable {
        struct Cache: Decodable { let read, write: Int }
        let input, output, reasoning: Int
        let cache: Cache
    }

    struct Info: Decodable {
        let id, role: String
        let providerID, modelID: String?
        let tokens: Tokens?
        let cost: Double?
    }

    struct Message: Decodable { let info: Info }
    let info: Identity
    let messages: [Message]
}

public extension DelegationInbox {
    /// Notes the worker's cost on its session receipt; also after the report, which it belongs to.
    /// A lead decision already recorded stays.
    @discardableResult
    func noteSessionCost(id: String, cost: ExternalDelegationReceipt.Cost) -> Bool {
        guard var receipt = sessionReceipt(id: id) else { return false }
        var measured = cost
        measured.leadDecision = receipt.cost?.leadDecision
        measured.correctionRounds = receipt.cost?.correctionRounds
        measured.merged = receipt.cost?.merged
        receipt.cost = measured
        return (try? save(receipt)) != nil
    }

    /// Notes that the worker's branch reached the main line; once is enough.
    @discardableResult
    func noteSessionMerged(id: String, now: Date = Date()) -> Bool {
        updateSessionCost(id: id, now: now) { $0.merged = true }
    }

    /// Mirrors the lead's decision on a handback onto the delegation's session receipt, so
    /// acceptance can be measured next to the cost without reading the handback ledger.
    @discardableResult
    func noteSessionLeadDecision(_ handback: LeadHandbackReceipt, now: Date = Date()) -> Bool {
        guard let decision = handback.decisions.last else { return false }
        let rounds = handback.decisions.filter { $0.outcome == .changesRequested }.count
        noteLineDecisions(id: handback.delegationID, outcomes: handback.decisions.map(\.outcome), now: now)
        return updateSessionCost(id: handback.delegationID, now: now) {
            $0.leadDecision = decision.outcome.rawValue
            $0.correctionRounds = rounds
        }
    }

    /// The declared agent ID a board start writes on its receipt (`CockpitBoardStart.agentID`); it grants nothing.
    static let boardStartAgentID = "board-start"

    /// A lead's decision on a reported delegation without a handback receipt (a Claude or OpenCode
    /// worker has no native Goal binding): only measured, nothing is forwarded or integrated. The
    /// caller has checked that the deciding session is the requester and the project's lead. With a
    /// `requester` only a session's own receipt counts (`sessionReceipt`), as before. A nil `requester`
    /// is only a receipt its project's lead alone decides (`leadDecidesWithoutRequester`): a board start
    /// (TC#34) or a report the Cockpit handed to the lead as text (TC#64). No other agent's receipt opens.
    /// Each decision request counts once, a technical retry of the same request never reaches here again.
    @discardableResult
    func noteSessionLeadDecision(
        id: String, outcome: LeadHandbackDecision.Outcome, requester: String?, now: Date = Date(),
    ) -> Bool {
        let read = requester == nil ? leadDecidedReceipt(id:) : sessionReceipt(id:)
        guard let receipt = read(id), receipt.state == .reported,
              receipt.requesterSessionID?.uppercased() == requester?.uppercased() else { return false }
        noteLineDecision(id: id, outcome: outcome, now: now)
        return updateCost(id: id, read: read, now: now) {
            $0.leadDecision = outcome.rawValue
            $0.correctionRounds = ($0.correctionRounds ?? 0) + (outcome == .changesRequested ? 1 : 0)
        }
    }

    /// A session's own receipt only (`sessionReceipt`); a board start's cost is changed by its decision alone.
    func updateSessionCost(
        id: String, now: Date, _ change: (inout ExternalDelegationReceipt.Cost) -> Void,
    ) -> Bool {
        updateCost(id: id, read: sessionReceipt(id:), now: now, change)
    }
}

private extension DelegationInbox {
    /// A receipt without a requesting tile that its project's lead alone decides; nil for any other receipt.
    func leadDecidedReceipt(id: String) -> ExternalDelegationReceipt? {
        externalReceipt(id: id).flatMap { $0.leadDecidesWithoutRequester ? $0 : nil }
    }

    /// Reads the receipt afresh through `read`, so a write in between (the line's decision) is not overwritten.
    func updateCost(
        id: String, read: (String) -> ExternalDelegationReceipt?, now: Date,
        _ change: (inout ExternalDelegationReceipt.Cost) -> Void,
    ) -> Bool {
        guard var receipt = read(id) else { return false }
        var cost = receipt.cost ?? .init(
            usage: nil, model: nil, turns: nil, wallSeconds: nil, contextProfile: nil, measuredAt: now,
        )
        let before = cost
        change(&cost)
        guard cost != before || receipt.cost == nil else { return true }
        receipt.cost = cost
        return (try? save(receipt)) != nil
    }
}

/// Cost by task class × model × context profile over finished delegations: the measurement that
/// decides whether cheaper models and the slim worker profile save quota without losing quality.
public struct DelegationCostGroup: Equatable, Sendable, Identifiable {
    public struct Key: Hashable, Sendable {
        public let taskClass: String
        public let model: String
        public let profile: String
        public let effort: String

        public init(taskClass: String, model: String, profile: String, effort: String = "?") {
            self.taskClass = taskClass
            self.model = model
            self.profile = profile
            self.effort = effort
        }
    }

    public let key: Key
    public let count: Int
    /// Delegations with readable token records; the medians are over these.
    public let measured: Int
    public let median: TokenUsage?
    public let medianTurns: Int?
    /// Reported `erfolg`.
    public let succeeded: Int
    /// Delegations the lead decided on, and those it accepted.
    public let decided: Int
    public let accepted: Int
    public let deliveryGates: Int
    /// All attempt costs divided by accepted tasks; nil if no acceptance or any measurement is missing.
    public let tokensPerAccepted: Double?
    public let usdPerAccepted: Double?
    /// Delegations whose branch reached the main line.
    public let merged: Int

    public var id: Key {
        key
    }

    /// Accepted share of decided reports; nil until the lead decided at least one.
    public var acceptanceRate: Double? {
        decided == 0 ? nil : Double(accepted) / Double(decided)
    }

    /// Reported receipts only, grouped and sorted by count.
    public static func aggregate(_ receipts: [ExternalDelegationReceipt]) -> [DelegationCostGroup] {
        let reported = receipts.filter { $0.report != nil }
        let groups = Dictionary(grouping: reported, by: key(of:))
        return groups.map { make($0.key, $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : "\($0.key)" < "\($1.key)" }
    }

    static func key(of receipt: ExternalDelegationReceipt) -> Key {
        Key(
            taskClass: receipt.jevRecommendation?.taskClass ?? "–",
            model: receipt.cost?.model ?? receipt.model ?? "?",
            profile: receipt.cost?.contextProfile?.rawValue ?? "?",
            effort: receipt.reasoning ?? "?",
        )
    }

    private static func make(_ key: Key, _ items: [ExternalDelegationReceipt]) -> DelegationCostGroup {
        let costs = items.compactMap(\.cost)
        let usages = costs.compactMap(\.usage)
        let decisions = costs.compactMap(\.leadDecision)
        return DelegationCostGroup(
            key: key, count: items.count, measured: usages.count,
            median: usages.isEmpty ? nil : TokenUsage(
                input: median(usages.map(\.input)) ?? 0, cachedInput: median(usages.map(\.cachedInput)) ?? 0,
                cacheWrite: median(usages.map(\.cacheWrite)) ?? 0, output: median(usages.map(\.output)) ?? 0,
            ),
            medianTurns: median(costs.compactMap(\.turns)),
            succeeded: items.count(where: { $0.report?.outcome == DelegationOutcome.success.rawValue }),
            decided: decisions.count(where: { ["accepted", "changesRequested"].contains($0) }),
            accepted: decisions.count(where: { $0 == "accepted" }),
            deliveryGates: decisions.count(where: { $0 == "externalDeliveryGate" }),
            tokensPerAccepted: tokensPerAccepted(items), usdPerAccepted: usdPerAccepted(items),
            merged: costs.count(where: { $0.merged == true }),
        )
    }

    /// The lower median of an even count, so the value is one that was measured.
    static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[(sorted.count - 1) / 2]
    }

    private static func tokensPerAccepted(_ items: [ExternalDelegationReceipt]) -> Double? {
        let accepted = items.count(where: { $0.cost?.leadDecision == "accepted" })
        let usages = items.compactMap { $0.cost?.usage }
        guard accepted > 0, usages.count == items.count else { return nil }
        return Double(usages.reduce(.zero, +).total) / Double(accepted)
    }

    private static func usdPerAccepted(_ items: [ExternalDelegationReceipt]) -> Double? {
        let accepted = items.count(where: { $0.cost?.leadDecision == "accepted" })
        let dollars = items.compactMap { $0.cost?.costUSD }
        guard accepted > 0, dollars.count == items.count else { return nil }
        return dollars.reduce(0, +) / Double(accepted)
    }
}
