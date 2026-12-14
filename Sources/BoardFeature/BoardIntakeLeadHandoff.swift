import CoreDomain
import Foundation

/// An open decision the intake pass leaves to the project's lead (TC#175, plan §5.2 Nr. 4a): the issue
/// stays in „Briefing“ and the pass names the decision in one `LEAD` report line. An empty `decision` is an
/// issue the pass left in „Briefing“ without naming one.
public struct BoardIntakeLeadDecision: Equatable, Sendable {
    public var reference: BoardIssueReference
    public var decision: String

    public init(reference: BoardIssueReference, decision: String) {
        self.reference = reference
        self.decision = decision
    }
}

/// What the Cockpit does with a reported lead decision: wake the lead while the issue stays in „Briefing“,
/// wait while the listing has not caught up, drop it once the issue went elsewhere.
public enum BoardIntakeLeadHandoffStep: Equatable, Sendable {
    case wake, wait, drop
}

public extension BoardIntake {
    static let leadLineMark = "LEAD"
    /// The pass is asked for sentences of this length, so ten lines with reference stay within the 1200
    /// characters a report keeps; a longer one is cut here.
    static let leadDecisionLength = 80
    /// Quotes or code marks a model may put around the line.
    private static let leadLineEdges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "`“\"*"))
    private static let leadLineStart = "-*•#> `„\""

    /// The `LEAD owner/repo#12: <one sentence>` lines of a pass report, for issues of the pass's own batch
    /// (repository compared case-insensitively); the first line per issue counts, an empty one none. A batch
    /// issue of `intakeRepository` may have been transferred into its project repository (plan §4.1): then a
    /// line may name the new reference outside the intake repository, at most one per such issue.
    static func leadDecisions(
        in report: String, batch: [BoardIssueReference], intakeRepository: String? = nil,
    ) -> [BoardIntakeLeadDecision] {
        let intake = intakeRepository?.lowercased()
        var transfers = batch.count { $0.repository.lowercased() == intake }
        var found: [BoardIntakeLeadDecision] = []
        for line in report.split(whereSeparator: \.isNewline) {
            guard let (named, decision) = leadLine(line) else { continue }
            var reference = batch.first { $0.text.lowercased() == named.lowercased() }
            let transferred = reference == nil && transfers > 0
            if transferred, let moved = issueReference(named), moved.repository.lowercased() != intake {
                reference = moved
            }
            guard let reference, !found.contains(where: { $0.reference == reference }) else { continue }
            if !batch.contains(reference) {
                transfers -= 1
            }
            found.append(BoardIntakeLeadDecision(reference: reference, decision: decision))
        }
        return found
    }

    /// The new reference must replace a missing intake reference and appear in the current listing.
    /// An error or a destination still absent from the listing keeps the pass for a later slot.
    @MainActor
    static func listedIntakeBatch(
        _ batch: [BoardIssueReference], listed: [String: BoardIssueReference], intakeRepository: String?,
        transferredTo: @MainActor (BoardIssueReference) async throws -> BoardIssueReference?,
    ) async -> (references: [BoardIssueReference], transfers: [BoardIssueReference], waiting: Bool) {
        var references: [BoardIssueReference] = []
        var transfers: [BoardIssueReference] = []
        var waiting = false
        for source in batch {
            let original = listed[source.text.lowercased()]
            guard source.repository.lowercased() == intakeRepository?.lowercased(), original == nil else {
                references.append(original ?? source)
                continue
            }
            do {
                guard let target = try await transferredTo(source) else {
                    references.append(source)
                    continue
                }
                guard let destination = listed[target.text.lowercased()] else {
                    waiting = true
                    continue
                }
                references.append(destination)
                transfers.append(destination)
            } catch {
                waiting = true
            }
        }
        return (references, transfers, waiting)
    }

    /// A transfer's Location header points to a new issue on the GitHub API.
    static func transferDestination(_ value: String?) -> BoardIssueReference? {
        guard let location = value.flatMap({ URL(string: $0) }),
              location.scheme == "https", location.host == "api.github.com" else { return nil }
        let parts = location.pathComponents
        guard parts.count == 6, parts[1] == "repos", parts[4] == "issues",
              let number = Int(parts[5]), number > 0 else { return nil }
        return BoardIssueReference(repository: "\(parts[2])/\(parts[3])", number: number)
    }

    /// Reference and sentence of one `LEAD` line; list marks, headings, bold and quotes around it are ignored.
    private static func leadLine(_ line: Substring) -> (String, String)? {
        let text = line.trimmingCharacters(in: .whitespaces).drop { leadLineStart.contains($0) }
        guard text.hasPrefix(leadLineMark) else { return nil }
        let rest = text.dropFirst(leadLineMark.count)
        guard rest.first == " " || rest.first == "*", let colon = rest.firstIndex(of: ":") else { return nil }
        let named = rest[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: " *`"))
        let decision = rest[rest.index(after: colon)...].trimmingCharacters(in: leadLineEdges)
        return decision.isEmpty ? nil : (named, String(decision.prefix(leadDecisionLength)))
    }

    /// `owner/repo#12`, nil for anything else.
    private static func issueReference(_ text: String) -> BoardIssueReference? {
        let parts = text.split(separator: "#")
        guard parts.count == 2, parts[0].split(separator: "/").count == 2, let number = Int(parts[1]), number > 0
        else { return nil }
        return BoardIssueReference(repository: String(parts[0]), number: number)
    }

    /// `column` is the issue's column in the current listing, nil when it is not listed (yet).
    static func leadHandoffStep(column: BoardColumn?) -> BoardIntakeLeadHandoffStep {
        switch column {
        case .briefing: .wake
        case .eingang, nil: .wait
        default: .drop
        }
    }

    /// Keep named decisions ahead of fallback events and include any exhausted status writes.
    static func handoffDecisions(
        _ named: [BoardIntakeLeadDecision], withoutLine: [BoardIssueReference],
        abandoned: [(BoardIssueReference, BoardColumn)], attempts: Int,
    ) -> [[BoardIntakeLeadDecision]] {
        let missing = abandoned.map(\.0).filter { !withoutLine.contains($0) }
        let statuses = Dictionary(abandoned, uniquingKeysWith: { first, _ in first })
        let unnamed = (withoutLine + missing)
            .filter { issue in !named.contains { $0.reference == issue } }
            .map { BoardIntakeLeadDecision(reference: $0, decision: "") }
        return [named, unnamed].map { phase in
            phase.map { decision in
                guard let column = statuses[decision.reference] else { return decision }
                let note = "Achtung: Das Issue steht noch im „Eingang“, das Cockpit konnte den gemeldeten Status "
                    + "„\(column.rawValue)“ nach \(attempts) Versuchen nicht setzen; setz genau diesen Status."
                let text = decision.decision.isEmpty ? note : note + " " + decision.decision
                return BoardIntakeLeadDecision(reference: decision.reference, decision: text)
            }
        }
    }

    /// The transfer endpoint can briefly show the source issue. Only a closed issue needs no further lookup.
    static func isClosedIssue(_ data: Data) -> Bool {
        struct IssueState: Decodable {
            let state: String
        }
        return (try? JSONDecoder().decode(IssueState.self, from: data).state) == "closed"
    }

    /// The reference an issue of the GitHub API names for itself (`repository_url` and `number`).
    static func issueReference(in data: Data) -> BoardIssueReference? {
        struct Issue: Decodable {
            let repositoryURL: String
            let number: Int

            enum CodingKeys: String, CodingKey {
                case repositoryURL = "repository_url"
                case number
            }
        }
        guard let issue = try? JSONDecoder().decode(Issue.self, from: data), issue.number > 0,
              let url = URL(string: issue.repositoryURL), url.scheme == "https", url.host == "api.github.com"
        else { return nil }
        let parts = url.pathComponents
        guard parts.count == 4, parts[1] == "repos" else { return nil }
        return BoardIssueReference(repository: "\(parts[2])/\(parts[3])", number: issue.number)
    }

    /// The API path a redirect points to; nil for any other host, so the token never leaves the API.
    static func apiRedirectPath(_ location: String?) -> String? {
        guard let location else { return nil }
        if location.hasPrefix("/"), !location.hasPrefix("//") {
            return location
        }
        guard let url = URL(string: location), url.scheme == "https", url.host == "api.github.com",
              url.user == nil, url.port == nil, !url.path.isEmpty else { return nil }
        return url.path + (url.query.map { "?\($0)" } ?? "")
    }

    /// The event for the lead: issue, the open decision in one sentence (or none named), who decides what.
    static func leadEvent(_ decision: BoardIntakeLeadDecision) -> String {
        let open = decision.decision.isEmpty
            ? "Briefing prüfen. Der Durchlauf nannte keine offene Entscheidung."
            : "Offene Entscheidung: \(decision.decision)"
        return """
        [Cockpit] Board-Eingang: \(decision.reference.text) steht nach dem Eingangsdurchlauf in „Briefing“ \
        und wartet auf dich als Lead. \(open)
        Entscheide selbst, trag es unter „## Entscheidungen“ ein und setz das Issue nach „Bereit“, sobald das \
        Briefing vollständig ist. Den Nutzer fragst du nur bei Geld, einer neuen Produktionsfreigabe, \
        Zugangsdaten, Irreversiblem oder Kommunikation mit Dritten.
        """
    }

    /// Legacy (before TC#175): open questions of `repository` in „Wartet auf dich“ with the intake label.
    static func legacyClarifications(in items: [BoardItem], repository: String) -> [BoardItem] {
        items.filter {
            $0.reference.repository.lowercased() == repository.lowercased() && $0.column == .wartetAufDich
                && $0.labels.contains(BoardIntakeLabel.clarification)
        }
        .sorted { $0.reference.number < $1.reference.number }
    }

    /// One event per project for the legacy questions; nothing is answered or moved automatically.
    static func legacyClarificationEvent(_ items: [BoardItem]) -> String {
        let links = items.map { "- https://github.com/\($0.reference.repository)/issues/\($0.reference.number)" }
        return """
        [Cockpit] Board-Eingang, Altbestand: Diese Issues stehen aus einem Eingangsdurchlauf mit Label \
        \(BoardIntakeLabel.clarification) auf „Wartet auf dich“:
        \(links.joined(separator: "\n"))
        Prüf je Issue, ob die Frage eine Lead-Entscheidung ist (Reihenfolge, Technik, Korrektur, Umfang). Die \
        entscheidest du selbst, entfernst das Label und setzt das Issue zurück nach „Briefing“ bzw. „Bereit“; echte \
        Nutzerfragen bleiben stehen. Das Cockpit beantwortet und verschiebt nichts automatisch.
        """
    }
}
