import Foundation

/// One planned sub-issue as the lead drafts it (board plan §6.2).
public struct BoardSubIssueDraft: Equatable, Sendable {
    public var title: String
    public var result: String
    public var e2eStep: String
    /// Module or narrow file allowlist.
    public var allowlist: [String]
    public var openDecisions: [String]
    public var ownedByLead: Bool

    public init(
        title: String, result: String, e2eStep: String, allowlist: [String],
        openDecisions: [String] = [], ownedByLead: Bool = false,
    ) {
        self.title = title
        self.result = result
        self.e2eStep = e2eStep
        self.allowlist = allowlist
        self.openDecisions = openDecisions
        self.ownedByLead = ownedByLead
    }
}

public enum BoardSplitViolation: Equatable, Sendable {
    case noSubIssues
    case missingResult(title: String)
    case missingE2EStep(title: String)
    case missingAllowlist(title: String)
    case openDecision(title: String)
    case lastIsNotIntegration
    case integrationNotOwnedByLead

    public var text: String {
        switch self {
        case .noSubIssues: "Keine Sub-Issues geplant"
        case let .missingResult(title): "„\(title)“: beobachtbares Ergebnis fehlt"
        case let .missingE2EStep(title): "„\(title)“: E2E-Satz fehlt"
        case let .missingAllowlist(title): "„\(title)“: Modul bzw. Datei-Allowlist fehlt"
        case let .openDecision(title): "„\(title)“: offene Entscheidung (gehört vorher in den Lead-Entscheid)"
        case .lastIsNotIntegration: "Das letzte Sub-Issue muss „\(BoardSplitRules.integrationTitle)“ heißen"
        case .integrationNotOwnedByLead: "„\(BoardSplitRules.integrationTitle)“ gehört dem Lead selbst"
        }
    }
}

/// Pure checks of the splitting rules that can be judged mechanically; vertical slices and the
/// "einfach" rule of thumb stay with the lead.
public enum BoardSplitRules {
    public static let integrationTitle = "Integration und Gesamt-E2E"

    public static func violations(in drafts: [BoardSubIssueDraft]) -> [BoardSplitViolation] {
        guard let last = drafts.last else { return [.noSubIssues] }
        var found: [BoardSplitViolation] = drafts.flatMap(draftViolations)
        if last.title != integrationTitle {
            found.append(.lastIsNotIntegration)
        } else if !last.ownedByLead {
            found.append(.integrationNotOwnedByLead)
        }
        return found
    }

    private static func draftViolations(_ draft: BoardSubIssueDraft) -> [BoardSplitViolation] {
        func blank(_ text: String) -> Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var found: [BoardSplitViolation] = []
        if blank(draft.result) {
            found.append(.missingResult(title: draft.title))
        }
        if blank(draft.e2eStep) {
            found.append(.missingE2EStep(title: draft.title))
        }
        if draft.allowlist.allSatisfy(blank) {
            found.append(.missingAllowlist(title: draft.title))
        }
        if !draft.openDecisions.isEmpty {
            found.append(.openDecision(title: draft.title))
        }
        return found
    }
}
