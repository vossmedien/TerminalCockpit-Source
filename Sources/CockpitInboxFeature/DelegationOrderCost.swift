import CoreDomain
import Foundation

/// Why the saving against the everyday mode is not stated (SPAR-AC-10): a number without a measured
/// baseline would be invented.
public enum OrderSavingsGap: String, Equatable, Sendable {
    /// No measured everyday delegation of this task class exists yet.
    case noBaseline
    /// At least one part of the order has no measured cost.
    case unmeasuredOrder
    /// The parts do not share one task class.
    case mixedClasses
    /// Nothing of the order was accepted yet, so there is no accepted result to compare.
    case noAcceptedPart
}

/// "Gespart" only with a measured baseline; otherwise the named reason.
public enum OrderSavings: Equatable, Sendable {
    case notCalculated(OrderSavingsGap)
    /// Expected everyday cost (baseline per accepted task × accepted parts) minus the measured actual.
    case measured(baselineUSD: Double, actualUSD: Double)

    public var amountUSD: Double? {
        guard case let .measured(baselineUSD, actualUSD) = self else { return nil }
        return baselineUSD - actualUSD
    }
}

/// What the order's parts cost together, measured, and what was saved against the everyday mode.
public struct DelegationOrderCost: Equatable, Sendable {
    public var measuredParts: Int
    public var unmeasuredParts: Int
    /// Only when every part's charge is measured; otherwise nil, never a partial sum from one part.
    public var costUSD: Double?
    /// Only when every part's token record is measured.
    public var tokens: Int?
    /// Only when every decided part's review cost is measured.
    public var reviewCostUSD: Double?
    public var savings: OrderSavings

    public init(
        measuredParts: Int = 0, unmeasuredParts: Int = 0, costUSD: Double? = nil, tokens: Int? = nil,
        reviewCostUSD: Double? = nil, savings: OrderSavings = .notCalculated(.noBaseline),
    ) {
        self.measuredParts = measuredParts
        self.unmeasuredParts = unmeasuredParts
        self.costUSD = costUSD
        self.tokens = tokens
        self.reviewCostUSD = reviewCostUSD
        self.savings = savings
    }

    /// The visible cost line: measured sum, then the honest saving statement.
    public var summary: String {
        var line = "Summe: " + (costUSD.map(AcceptanceBudget.money) ?? "nicht gemessen")
        if unmeasuredParts > 0 {
            line += " · \(unmeasuredParts) Teil(e) nicht gemessen"
        }
        line += " · gespart: " + savingsText
        return line
    }

    public var savingsText: String {
        switch savings {
        case let .measured(baselineUSD, actualUSD):
            let saved = baselineUSD - actualUSD
            return AcceptanceBudget.money(saved)
        case let .notCalculated(gap):
            switch gap {
            case .noBaseline: return "nicht berechnet (keine Baseline)"
            case .unmeasuredOrder: return "nicht berechnet (Kosten nicht vollständig gemessen)"
            case .mixedClasses: return "nicht berechnet (gemischte Aufgabenklassen)"
            case .noAcceptedPart: return "nicht berechnet (noch nichts abgenommen)"
            }
        }
    }
}
