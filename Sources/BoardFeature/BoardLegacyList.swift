import CoreDomain
import Foundation

/// TC#169 legacy: before tickets were bound on a lead's start, work ran past the board. Once per project the
/// lead gets the open, unbound tickets left of "In Arbeit" whose number an existing delegation's text names
/// (`#42` or `…/issues/42`). It is a list for the lead to judge; nothing is bound from free text.
public enum BoardLegacyList {
    public static let openColumns: Set<BoardColumn> = [.eingang, .zugeordnet, .briefing, .bereit]

    public struct Entry: Equatable, Sendable {
        public var item: BoardItem
        public var delegations: [String]
    }

    /// `evidence`: delegation ID and its text (goal, report summary). Ordered by issue number.
    public static func entries(
        items: [BoardItem], repository: String, evidence: [(id: String, text: String)],
    ) -> [Entry] {
        let mentions = evidence.map { ($0.id, numbers(in: $0.text, repository: repository)) }
        return items.filter {
            $0.reference.repository.lowercased() == repository.lowercased() && $0.binding == nil
                && openColumns.contains($0.column)
        }
        .sorted { $0.reference.number < $1.reference.number }
        .compactMap { item in
            let ids = mentions.filter { $0.1.contains(item.reference.number) }.map(\.0).sorted()
            return ids.isEmpty ? nil : Entry(item: item, delegations: ids)
        }
    }

    /// Issue numbers a text names as `#<n>` (another `owner/repo#<n>` not) or `<repository>/issues/<n>`; the number
    /// ends at a non-alphanumeric character (`#12abc` and hex colours like `#1a2b3c` are no issue).
    public static func numbers(in text: String, repository: String) -> Set<Int> {
        var found = Set<Int>()
        let characters = Array(text.lowercased())
        let link = Array(repository.lowercased() + "/issues/")
        var index = 0
        while index < characters.count {
            var start: Int?
            if characters[index] == "#", ownReference(before: index, in: characters, repository: repository) {
                start = index + 1
            } else if matches(link, at: index, in: characters) {
                start = index + link.count
            }
            guard let first = start else {
                index += 1
                continue
            }
            var end = first
            while end < characters.count, characters[end].isASCII, characters[end].isNumber {
                end += 1
            }
            let closed = end == characters.count || !(characters[end].isLetter || characters[end].isNumber)
            if end > first, end - first <= 9, closed, let number = Int(String(characters[first ..< end])), number > 0 {
                found.insert(number)
            }
            index = max(end, index + 1)
        }
        return found
    }

    /// The one notice for the lead; nil when no ticket qualifies.
    public static func message(repository: String, entries: [Entry]) -> String? {
        guard !entries.isEmpty else { return nil }
        let lines = entries.map { entry in
            "- #\(entry.item.reference.number) „\(entry.item.title)“ (\(entry.item.column.rawValue)): Aufträge "
                + entry.delegations.joined(separator: ", ")
        }
        return """
        [Cockpit] Board-Altbestand \(repository), einmalige Liste: Diese offenen Tickets stehen links von \
        „In Arbeit“ ohne Bindung, obwohl vorhandene Aufträge ihre Nummer nennen. Das Cockpit bindet nichts aus \
        Freitext; prüfe je Ticket den Stand. Neue Aufträge dazu nennen das Feld „ticket“.
        """ + "\n" + lines.joined(separator: "\n")
    }

    /// `#` after `owner/repo` counts only for this repository; `TC#12` or a bare `#12` count.
    private static func ownReference(before index: Int, in characters: [Character], repository: String) -> Bool {
        var start = index
        while start > 0, characters[start - 1].isLetter || characters[start - 1].isNumber
            || "-_./".contains(characters[start - 1]) {
            start -= 1
        }
        let token = String(characters[start ..< index])
        return !token.contains("/") || token == repository.lowercased()
    }

    private static func matches(_ prefix: [Character], at index: Int, in characters: [Character]) -> Bool {
        guard index + prefix.count <= characters.count else { return false }
        return Array(characters[index ..< index + prefix.count]) == prefix
    }
}
