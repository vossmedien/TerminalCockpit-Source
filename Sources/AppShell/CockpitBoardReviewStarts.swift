import CoreDomain
import Foundation

/// TC#257: the book of review period starts (`board-review-starts.json` in the app support folder, next to
/// `board-lead-bindings.json`): per issue, without the candidate, when the cockpit first saw it in "Bitte prüfen"
/// with its delivered commit. It survives a restart and a new build, so the 7-day period (AC-6) runs out on time;
/// a missing or broken file reads as empty, which only starts the period later (the safe direction).
/// Ceiling: an entry stays until its item is back in work ("Noch kaputt"); one short line per reviewed issue.
struct CockpitBoardReviewStarts: Codable, Equatable {
    private(set) var starts: [String: Date] = [:]

    static func key(_ reference: BoardIssueReference) -> String {
        reference.text.lowercased()
    }

    func start(of reference: BoardIssueReference) -> Date? {
        starts[Self.key(reference)]
    }

    mutating func record(_ reference: BoardIssueReference, at date: Date) {
        starts[Self.key(reference)] = date
    }

    /// Whether an entry was removed, so an unchanged book is not written again.
    mutating func forget(_ reference: BoardIssueReference) -> Bool {
        starts.removeValue(forKey: Self.key(reference)) != nil
    }

    static func decoded(from data: Data?) -> CockpitBoardReviewStarts {
        guard let data else { return CockpitBoardReviewStarts() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(CockpitBoardReviewStarts.self, from: data)) ?? CockpitBoardReviewStarts()
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(self)
    }
}
