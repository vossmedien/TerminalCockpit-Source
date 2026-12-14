import Foundation

/// The acceptance budget of one delegation (SPAR-AC-7): how often the lead may ask for changes and
/// what the review cost. The two rounds are the existing product rule, not a new one; this type only
/// makes it visibly countable and refuses the third round at the effect.
public struct AcceptanceBudget: Equatable, Sendable {
    /// Rounds per bounded implementation package; the same constant the check-depth rule uses.
    public static let maximumCorrectionRounds = CheckDepth.maximumReviewRounds

    public var correctionRounds: Int
    /// What the lead's review of this delegation cost, when the CLI record measured it.
    public var reviewCostUSD: Double?
    public var reviewTokens: Int?

    public init(correctionRounds: Int = 0, reviewCostUSD: Double? = nil, reviewTokens: Int? = nil) {
        self.correctionRounds = max(0, correctionRounds)
        self.reviewCostUSD = reviewCostUSD
        self.reviewTokens = reviewTokens
    }

    public var remainingRounds: Int {
        max(0, Self.maximumCorrectionRounds - correctionRounds)
    }

    public var allowsAnotherCorrection: Bool {
        correctionRounds < Self.maximumCorrectionRounds
    }

    /// One line for the receipt and the settings: rounds used, and the measured review cost.
    public var summary: String {
        let rounds = "Abnahme \(correctionRounds)/\(Self.maximumCorrectionRounds)"
        guard let cost = reviewCostUSD.map(AcceptanceBudget.money) else {
            return rounds + " · Review-Kosten nicht gemessen"
        }
        return rounds + " · Review " + cost
    }

    /// A third round is refused with the lead's three existing ways out, never a silent fourth try.
    public func refusal(correctionRounds rounds: Int? = nil) -> AcceptanceRefusal? {
        let used = rounds ?? correctionRounds
        guard used >= Self.maximumCorrectionRounds else { return nil }
        return .roundsExhausted(used: used, maximum: Self.maximumCorrectionRounds)
    }

    public static func money(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 3
        formatter.maximumFractionDigits = 4
        formatter.locale = Locale(identifier: "de_DE")
        return (formatter.string(from: NSNumber(value: value)) ?? String(format: "%.4f", value)) + " $"
    }
}

/// Why a correction was refused after the budget is spent (SPAR-AC-7).
public enum AcceptanceRefusal: Equatable, Sendable, Error, LocalizedError {
    case roundsExhausted(used: Int, maximum: Int)

    public var errorDescription: String? {
        switch self {
        case let .roundsExhausted(used, maximum):
            "Abnahme: \(used)/\(maximum) Korrekturrunden verbraucht. Jetzt entscheiden: annehmen mit "
                + "dokumentierter Restlücke, Aufgabe zurückziehen oder den Teil kleiner schneiden."
        }
    }
}

/// What the acceptance of one order looks like right now: accepted of decided, open parts, rounds and
/// the measured review cost. Built from the existing receipts; it invents no baseline (D5).
public struct AcceptanceLedger: Equatable, Sendable {
    public var accepted: Int
    public var decided: Int
    public var open: Int
    public var correctionRounds: Int
    /// Sum of the measured review costs; nil when at least one accepted part was not measured.
    public var reviewCostUSD: Double?

    public init(
        accepted: Int = 0, decided: Int = 0, open: Int = 0, correctionRounds: Int = 0, reviewCostUSD: Double? = nil,
    ) {
        self.accepted = accepted
        self.decided = decided
        self.open = open
        self.correctionRounds = correctionRounds
        self.reviewCostUSD = reviewCostUSD
    }

    public var acceptanceRate: Double? {
        decided == 0 ? nil : Double(accepted) / Double(decided)
    }

    /// The measured review cost, or the explicit "not measured" instead of a zero.
    public var reviewCostText: String {
        guard let reviewCostUSD else { return "nicht gemessen" }
        return AcceptanceBudget.money(reviewCostUSD)
    }

    /// "Abnahme 3/4" — the count the goal asks for; never a percentage that hides the open parts.
    public var summary: String {
        var line = "Abnahme \(accepted)/\(decided)"
        if open > 0 {
            line += " · \(open) offen"
        }
        line += " · Korrekturrunden \(min(correctionRounds, AcceptanceBudget.maximumCorrectionRounds))"
            + "/\(AcceptanceBudget.maximumCorrectionRounds)"
        if let cost = reviewCostUSD {
            line += " · Review " + AcceptanceBudget.money(cost)
        } else if decided > 0 {
            line += " · Review-Kosten nicht gemessen"
        }
        return line
    }

    /// Aggregates the decisions and rounds of the given parts; a part without measurement keeps the
    /// review cost unknown instead of reporting a wrong sum (the project rule: missing ≠ zero).
    public static func aggregate(_ parts: [AcceptanceBudget], accepted: Int, decided: Int, open: Int) -> Self {
        let rounds = parts.reduce(0) { $0 + $1.correctionRounds }
        let costs = parts.compactMap(\.reviewCostUSD)
        return .init(
            accepted: accepted, decided: decided, open: open, correctionRounds: rounds,
            reviewCostUSD: decided > 0 && costs.count == decided ? costs.reduce(0, +) : nil,
        )
    }
}
