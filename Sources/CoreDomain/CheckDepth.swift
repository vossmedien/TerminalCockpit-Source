import Foundation

/// Areas where a mistake is expensive or cannot be undone. Touching one raises the check depth;
/// everything else gets the cheapest reliable check.
public enum RiskInvariant: String, Codable, CaseIterable, Sendable {
    case auth, migration, payment, deploy, irreversible

    public var title: String {
        switch self {
        case .auth: "Auth"
        case .migration: "Migrationen"
        case .payment: "Zahlungen"
        case .deploy: "Deploys"
        case .irreversible: "Irreversibles"
        }
    }

    /// Word beginnings that mark the area, in German and English.
    var stems: [String] {
        switch self {
        case .auth:
            [
                "authent",
                "authoriz",
                "autoris",
                "oauth",
                "login",
                "logout",
                "anmeld",
                "passw",
                "credential",
                "keychain",
                "zugangsdat",
            ]
        case .migration:
            ["migration", "migrat", "datenbankschema", "dbschema", "altertable"]
        case .payment:
            ["payment", "zahlung", "stripe", "billing", "checkout", "paypal", "rechnung", "subscription", "abrechnung"]
        case .deploy:
            [
                "deploy",
                "release",
                "produktion",
                "production",
                "notari",
                "testflight",
                "appstore",
                "veröffentlich",
                "publish",
            ]
        case .irreversible:
            ["irreversib", "lösch", "delete", "truncate", "purge", "wipe", "forcepush", "rmrf"]
        }
    }

    /// Whole words that mark the area but would match too much as a beginning ("author", "dropdown").
    var words: Set<String> {
        switch self {
        case .auth: ["auth", "authz", "authn", "sso", "jwt"]
        case .irreversible: ["drop"]
        default: []
        }
    }

    func matches(_ word: Substring) -> Bool {
        words.contains(String(word)) || stems.contains { word.hasPrefix($0) }
    }
}

/// How thoroughly a piece of work is checked, derived from a fixed list of invariants.
public struct CheckDepth: Equatable, Sendable {
    public static let maximumReviewRounds = 2

    public let invariants: [RiskInvariant]

    public var isElevated: Bool {
        !invariants.isEmpty
    }

    public init(invariants: [RiskInvariant]) {
        self.invariants = RiskInvariant.allCases.filter(invariants.contains)
    }

    /// Classifies task, goal and file texts by the invariants they touch.
    public static func assess(_ texts: [String]) -> CheckDepth {
        let joined = texts.joined(separator: " ").lowercased()
            .replacingOccurrences(of: "alter table", with: "altertable")
            .replacingOccurrences(of: "force push", with: "forcepush")
            .replacingOccurrences(of: "force-push", with: "forcepush")
            .replacingOccurrences(of: "rm -rf", with: "rmrf")
            .replacingOccurrences(of: "app store", with: "appstore")
        let words = joined.split { !$0.isLetter && !$0.isNumber }
        return CheckDepth(invariants: RiskInvariant.allCases.filter { invariant in
            words.contains(where: invariant.matches)
        })
    }

    /// The budget line that goes into a brief and a goal.
    public var budgetLine: String {
        let rounds = "höchstens \(Self.maximumReviewRounds) Review-Runden je abgegrenztem Implementierungspaket, "
            + "nicht über die gesamte Session oder das Goal; weitere Runden nur nach materieller Korrektur "
            + "oder bei offenem Befund, danach abschließen oder Blocker melden"
        guard isElevated else {
            return "Prüfbudget: günstigste verlässliche Prüfung (gezielter Test oder Build des geänderten "
                + "Bereichs); \(rounds)."
        }
        return "Prüfbudget erhöht (\(areas)): alle betroffenen Tests und ein unabhängiges Review des Diffs; "
            + "\(rounds)."
    }

    /// A shorter line for a `/goal` condition, which has little room.
    public var goalBudgetLine: String {
        let rounds = "max. \(Self.maximumReviewRounds) Review-Runden je Implementierungspaket, "
            + "nicht je Session/Goal; weitere Runde nur bei materieller Korrektur oder offenem Befund."
        return isElevated
            ? "Prüfbudget erhöht (\(areas)): betroffene Tests + 1 Review, \(rounds)"
            : "Prüfbudget: günstigste verlässliche Prüfung, \(rounds)"
    }

    private var areas: String {
        invariants.map(\.title).joined(separator: ", ")
    }
}
