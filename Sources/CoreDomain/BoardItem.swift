import Foundation

/// One issue on the board, addressed by its repository and number. The delegation carries the same
/// reference as its foreign key; nothing else links a board item to cockpit work.
public struct BoardIssueReference: Hashable, Codable, Sendable {
    public var repository: String
    public var number: Int

    public init(repository: String, number: Int) {
        self.repository = repository
        self.number = number
    }

    public var text: String {
        "\(repository)#\(number)"
    }
}

public enum BoardColumn: String, Codable, CaseIterable, Sendable {
    case eingang = "Eingang"
    case zugeordnet = "Zugeordnet"
    case briefing = "Briefing"
    case bereit = "Bereit"
    case inArbeit = "In Arbeit"
    case abnahme = "Abnahme"
    case umgesetzt = "Umgesetzt"
    case abgenommen = "Abgenommen"
    case wartetAufDich = "Wartet auf dich"
    case bittePruefen = "Bitte prüfen"
    case erledigt = "Erledigt"
    case unbekannt = "Unbekannt"

    /// Finished work: "Abgenommen" and its predecessor "Erledigt". Neither is open, counted or started.
    public var isDone: Bool {
        self == .abgenommen || self == .erledigt
    }
}

/// Labels the cockpit reads; all other labels pass through unchanged.
public enum BoardLabel {
    public static let reopened = "wiedereroeffnet"
    public static let blockReasonPrefix = "grund:"
    public static let blockReasons = [
        "wartet-auf-frage", "gate-rot", "kein-worker", "kontingent", "journey-ausstehend", "extern",
        waitingForCondition,
    ]
    public static let waitingForCondition = "bedingung"
    public static let delivered = "umgesetzt"

    public static func isDelivered(_ label: String) -> Bool {
        label.lowercased() == delivered
    }
}

/// The cockpit work bound to an item when its delegation starts.
public struct BoardWorkBinding: Equatable, Codable, Sendable {
    public var delegationID: String
    public var sessionID: String

    public init(delegationID: String, sessionID: String) {
        self.delegationID = delegationID
        self.sessionID = sessionID
    }
}

/// What the board holds for one item. Title and text stay in the board; the cockpit writes only the
/// status, the binding and the evidence fields (`candidate`, `deliveredIn`, `reviewRound`).
public struct BoardItem: Equatable, Codable, Sendable {
    public var reference: BoardIssueReference
    public var title: String
    public var column: BoardColumn
    public var labels: Set<String>
    /// The board's revision of this item; a write against an older revision is refused as stale.
    public var revision: String
    public var binding: BoardWorkBinding?
    /// `Kandidat`: the build or revision the current work is judged on.
    public var candidate: String?
    /// `Geliefert in`: the build number or live revision that carries the work.
    public var deliveredIn: String?
    /// `Prüfrunde` (0–2), the same count as the delegation's acceptance budget.
    public var reviewRound: Int
    /// `Komplexität` (`einfach`/`mittel`/`schwer`), read only: the lead sets it, Jev routes by it.
    public var complexity: String?
    /// The board's own option name when `column` is `unbekannt`, read only.
    public var unknownStatus: String?
    public var isClosed: Bool
    public var openSubIssues: Int

    public init(
        reference: BoardIssueReference, title: String, column: BoardColumn, labels: Set<String> = [],
        revision: String, binding: BoardWorkBinding? = nil, candidate: String? = nil,
        deliveredIn: String? = nil, reviewRound: Int = 0, complexity: String? = nil, unknownStatus: String? = nil,
        isClosed: Bool = false, openSubIssues: Int = 0,
    ) {
        self.reference = reference
        self.title = title
        self.column = column
        self.labels = labels
        self.revision = revision
        self.binding = binding
        self.candidate = candidate
        self.deliveredIn = deliveredIn
        self.reviewRound = reviewRound
        self.complexity = complexity
        self.unknownStatus = unknownStatus
        self.isClosed = isClosed
        self.openSubIssues = openSubIssues
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reference = try container.decode(BoardIssueReference.self, forKey: .reference)
        title = try container.decode(String.self, forKey: .title)
        column = try container.decode(BoardColumn.self, forKey: .column)
        labels = try container.decode(Set<String>.self, forKey: .labels)
        revision = try container.decode(String.self, forKey: .revision)
        binding = try container.decodeIfPresent(BoardWorkBinding.self, forKey: .binding)
        candidate = try container.decodeIfPresent(String.self, forKey: .candidate)
        deliveredIn = try container.decodeIfPresent(String.self, forKey: .deliveredIn)
        reviewRound = try container.decode(Int.self, forKey: .reviewRound)
        complexity = try container.decodeIfPresent(String.self, forKey: .complexity)
        unknownStatus = try container.decodeIfPresent(String.self, forKey: .unknownStatus)
        isClosed = try container.decodeIfPresent(Bool.self, forKey: .isClosed) ?? false
        openSubIssues = try container.decodeIfPresent(Int.self, forKey: .openSubIssues) ?? 0
    }

    public var isReopened: Bool {
        labels.contains(BoardLabel.reopened)
    }

    /// The ticket's known block reason (`grund:<wert>`), lowercased; an unknown value is no reason.
    public var blockReason: String? {
        labels.compactMap(Self.blockReasonLabel).min()
    }

    public static func blockReasonLabel(_ label: String) -> String? {
        let label = label.lowercased()
        guard label.hasPrefix(BoardLabel.blockReasonPrefix) else { return nil }
        let value = String(label.dropFirst(BoardLabel.blockReasonPrefix.count))
        return BoardLabel.blockReasons.contains(value) ? value : nil
    }
}

/// The board as the cockpit sees it. The GitHub adapter implements it; the board stays the truth.
public protocol BoardPort: Sendable {
    func item(_ reference: BoardIssueReference) async throws -> BoardItem
    /// Writes the item only when the board still holds `expectedRevision`; otherwise throws
    /// `BoardPortError.staleRevision` instead of overwriting.
    func write(_ item: BoardItem, expectedRevision: String) async throws -> BoardItem
    func comment(on reference: BoardIssueReference, text: String) async throws
}

public enum BoardPortError: Error, Equatable, Sendable {
    case notFound(BoardIssueReference)
    case staleRevision(BoardIssueReference)
}
