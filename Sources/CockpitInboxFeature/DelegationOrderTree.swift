import CoreDomain
import Foundation

/// One part of an order as the receipts measured it (SPAR-AC-10): state, dependency and the
/// measured cost. Nothing is estimated here; a missing measurement stays named as missing.
public struct DelegationOrderPart: Equatable, Sendable, Identifiable {
    public var id: String
    public var taskClass: String?
    /// The receipt state (`received` … `reported`); nil when no receipt covers this part.
    public var state: String?
    /// The lead's decision (`accepted`, `changesRequested`, `externalDeliveryGate`).
    public var decision: String?
    public var dependsOn: [String]
    public var ownedFiles: [String]
    public var model: String?
    public var costUSD: Double?
    /// Total tokens the worker's CLI recorded (new + cache read + cache write + output).
    public var tokens: Int?
    public var wallSeconds: Int?
    public var reviewCostUSD: Double?
    public var correctionRounds: Int
    public var merged: Bool
    /// Why a declined part did not start; nil otherwise.
    public var refusal: String?

    public init(
        id: String, taskClass: String? = nil, state: String? = nil, decision: String? = nil,
        dependsOn: [String] = [], ownedFiles: [String] = [], model: String? = nil, costUSD: Double? = nil,
        tokens: Int? = nil, wallSeconds: Int? = nil, reviewCostUSD: Double? = nil, correctionRounds: Int = 0,
        merged: Bool = false, refusal: String? = nil,
    ) {
        self.id = id
        self.taskClass = taskClass
        self.state = state
        self.decision = decision
        self.dependsOn = dependsOn
        self.ownedFiles = ownedFiles
        self.model = model
        self.costUSD = costUSD
        self.tokens = tokens
        self.wallSeconds = wallSeconds
        self.reviewCostUSD = reviewCostUSD
        self.correctionRounds = max(0, correctionRounds)
        self.merged = merged
        self.refusal = refusal
    }

    /// A part whose cost the worker's record did not cover; never counted as zero.
    public var costIsMeasured: Bool {
        costUSD != nil || tokens != nil
    }

    /// A declined part never ran, so it has no cost by definition — not an unmeasured one.
    public var neverRan: Bool {
        state == "declined"
    }

    public var isAccepted: Bool {
        decision == "accepted"
    }

    public var isOpen: Bool {
        decision == nil && state.map { ["declined", "ended", "failed_start"].contains($0) } != true
    }
}

/// Auftrag → Teilaufträge → Stand → gemessene Kosten (SPAR-AC-10). Built from the order's receipt, its
/// `planTree` and the receipts the parts name; the everyday receipts are the only baseline.
public struct DelegationOrderTree: Equatable, Sendable {
    public var orderID: String
    public var planID: String?
    public var spending: ExternalDelegationReceipt.SpendingRecord?
    public var parts: [DelegationOrderPart]
    public var cost: DelegationOrderCost

    public init(
        orderID: String, planID: String? = nil, spending: ExternalDelegationReceipt.SpendingRecord? = nil,
        parts: [DelegationOrderPart] = [], cost: DelegationOrderCost = .init(),
    ) {
        self.orderID = orderID
        self.planID = planID
        self.spending = spending
        self.parts = parts
        self.cost = cost
    }

    public var mode: SpendingMode {
        spending?.mode ?? .everyday
    }

    public var acceptedParts: Int {
        parts.count(where: \.isAccepted)
    }

    /// The header line: mode, confirmed profile and how many parts the order has.
    public var headerLine: String {
        var line = "Auftrag \(orderID)"
        line += " · " + (mode == .saving ? "Spar-Modus" : "Alltag")
        if let profile = spending?.profile {
            line += " · Profil \(profile)"
        } else if mode == .saving {
            line += " · kein Profil bestätigt"
        }
        line += " · " + (parts.count == 1 ? "1 Teilauftrag" : "\(parts.count) Teilaufträge")
        return line
    }

    /// One line per part: class, state or decision, measured cost.
    public static func partLine(_ part: DelegationOrderPart) -> String {
        var line = part.id
        if let taskClass = part.taskClass {
            line += " · " + taskClass
        }
        line += " · " + stateText(part)
        if let wallSeconds = part.wallSeconds {
            line += " · \(max(1, (wallSeconds + 30) / 60)) min"
        }
        line += " · " + (part.neverRan ? "kein Lauf" : (part.costUSD.map(AcceptanceBudget.money)
                ?? (part.costIsMeasured ? "Kosten nicht in USD" : "nicht gemessen")))
        if let review = part.reviewCostUSD {
            line += " · Review " + AcceptanceBudget.money(review)
        } else if part.decision != nil {
            line += " · Review-Kosten nicht gemessen"
        }
        if part.merged {
            line += " · integriert"
        }
        return line
    }

    public static func stateText(_ part: DelegationOrderPart) -> String {
        if let refusal = part.refusal, part.state == "declined" {
            return "abgelehnt: " + refusal
        }
        if !part.dependsOn.isEmpty, part.state == nil || part.isOpen {
            return "wartet auf " + part.dependsOn.joined(separator: ", ")
        }
        return decisionText(part.decision) ?? stateName(part.state)
    }

    static func decisionText(_ decision: String?) -> String? {
        switch decision {
        case "accepted": "abgenommen"
        case "changesRequested": "Korrektur gefordert"
        case "externalDeliveryGate": "Liefergate"
        default: nil
        }
    }

    private static let stateNames = [
        "received": "empfangen", "approved": "freigegeben", "declined": "abgelehnt", "started": "läuft",
        "unknown": "unbekannt", "reported": "berichtet", "forwarded": "an den Lead", "ended": "beendet",
        "failed_start": "Startfehler",
    ]

    static func stateName(_ state: String?) -> String {
        state.map { stateNames[$0] ?? $0 } ?? "kein Beleg"
    }
}

public extension DelegationOrderTree {
    /// Reads the order and its parts from the receipts; the baseline comes from everyday receipts only.
    init(order: ExternalDelegationReceipt, receipts: [ExternalDelegationReceipt]) {
        let byID = Dictionary(receipts.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let entries = order.planTree ?? [
            PlanTreeEntry(
                delegationID: order.id, state: order.state.rawValue,
                taskClass: order.jevRecommendation?.taskClass, ownedFiles: [],
                dependsOn: order.dependsOn ?? [], decision: order.cost?.leadDecision,
            ),
        ]
        let parts = entries.map { entry -> DelegationOrderPart in
            let receipt = byID[entry.delegationID]
            return DelegationOrderPart(
                id: entry.delegationID,
                taskClass: entry.taskClass ?? receipt?.jevRecommendation?.taskClass,
                state: receipt?.state.rawValue ?? entry.state,
                decision: receipt?.cost?.leadDecision ?? entry.decision,
                dependsOn: entry.dependsOn,
                ownedFiles: entry.ownedFiles,
                model: receipt?.cost?.model ?? receipt?.model,
                costUSD: receipt?.cost?.costUSD,
                tokens: receipt?.cost?.usage?.total,
                wallSeconds: receipt?.cost?.wallSeconds,
                reviewCostUSD: receipt?.cost?.reviewCostUSD,
                correctionRounds: receipt?.cost?.correctionRounds ?? 0,
                merged: receipt?.cost?.merged == true,
                refusal: receipt?.state == .declined ? (receipt?.reason ?? "ohne Grund") : nil,
            )
        }
        self.init(
            orderID: order.id, planID: order.planID, spending: order.spending, parts: parts,
            cost: .aggregate(parts, everyday: receipts.filter { $0.spendingMode == .everyday }),
        )
    }
}

public extension DelegationOrderCost {
    /// Sums what was measured and states the saving only with a measured everyday baseline of the
    /// same task class. A missing value never becomes a zero or a percentage.
    static func aggregate(_ parts: [DelegationOrderPart], everyday: [ExternalDelegationReceipt]) -> Self {
        let ran = parts.filter { !$0.neverRan }
        let costs = ran.compactMap(\.costUSD)
        let tokens = ran.compactMap(\.tokens)
        let decided = parts.filter { $0.decision != nil }
        let reviews = decided.compactMap(\.reviewCostUSD)
        let classes = Set(parts.compactMap(\.taskClass))
        return .init(
            measuredParts: ran.count(where: \.costIsMeasured),
            unmeasuredParts: ran.count(where: { !$0.costIsMeasured }),
            costUSD: !ran.isEmpty && costs.count == ran.count ? costs.reduce(0, +) : nil,
            tokens: !ran.isEmpty && tokens.count == ran.count ? tokens.reduce(0, +) : nil,
            reviewCostUSD: !decided.isEmpty && reviews.count == decided.count ? reviews.reduce(0, +) : nil,
            savings: savings(parts, classes: classes, everyday: everyday),
        )
    }

    private static func savings(
        _ parts: [DelegationOrderPart], classes: Set<String>, everyday: [ExternalDelegationReceipt],
    ) -> OrderSavings {
        guard parts.count(where: { !$0.costIsMeasured && !$0.neverRan }) == 0 else {
            return .notCalculated(.unmeasuredOrder)
        }
        guard classes.count == 1, let taskClass = classes.first else { return .notCalculated(.mixedClasses) }
        let accepted = parts.filter(\.isAccepted)
        guard !accepted.isEmpty, accepted.count == parts.count else { return .notCalculated(.noAcceptedPart) }
        let groups = DelegationCostGroup.aggregate(everyday)
        guard let baseline = groups.first(where: { $0.key.taskClass == taskClass })?.usdPerAccepted else {
            return .notCalculated(.noBaseline)
        }
        let actual = parts.compactMap(\.costUSD)
        guard actual.count == parts.count else { return .notCalculated(.unmeasuredOrder) }
        return .measured(baselineUSD: baseline * Double(accepted.count), actualUSD: actual.reduce(0, +))
    }
}

public extension DelegationInbox {
    /// The order tree as the receipts hold it; nothing is stored a second time.
    func orderTree(id: String, limit: Int = 500) -> DelegationOrderTree? {
        guard let order = externalReceipt(id: id) else { return nil }
        return DelegationOrderTree(order: order, receipts: recentReceipts(limit: limit))
    }
}
