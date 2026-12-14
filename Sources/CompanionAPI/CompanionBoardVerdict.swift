import Foundation

/// The iPhone's verdict on a board item in "Bitte prüfen" (board plan §7.3). The Mac applies it through
/// the same code as its own buttons; the issue is named as `repository#number`.
public struct CompanionBoardVerdict: Codable, Equatable, Sendable {
    public let issue: String
    /// true: "Passt"; false: "Noch kaputt".
    public let fits: Bool
    /// The waiting occurrence the user answered (`CompanionQuestion.questionID`, `board:<issue>:<state>`):
    /// the Mac refuses the verdict once the item moved on to another state (a later candidate), so an old
    /// notification never accepts newer work. Nil from older iPhones, which the Mac still accepts.
    public let occurrence: String?

    public init(issue: String, fits: Bool, occurrence: String? = nil) {
        self.issue = issue
        self.fits = fits
        self.occurrence = occurrence
    }

    /// `owner/repo#123`; the Mac still checks the board's allowlist.
    public var parsed: (repository: String, number: Int)? {
        guard let hash = issue.lastIndex(of: "#"), let number = Int(issue[issue.index(after: hash)...]),
              number > 0 else { return nil }
        let repository = String(issue[..<hash])
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }), repository.count <= 200 else { return nil }
        return (repository, number)
    }

    public var isValid: Bool {
        guard parsed != nil else { return false }
        guard let occurrence else { return true }
        return occurrence.count <= 300 && occurrence.hasPrefix(CompanionQuestion.boardQuestionPrefix + issue + ":")
    }

    /// The command ID of an answer to one waiting occurrence (`CompanionQuestion.questionID`) with
    /// these words: the same answer sent again (a repeated tap, a redelivered notification action) is
    /// the same command and the Mac's ledger runs it once. Another answer to the same occurrence is a
    /// different command; the board itself still writes at most one verdict per state.
    public static func commandID(occurrence: String, issue: String, fits: Bool, text: String?) -> UUID {
        let words = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let input = Array("\(occurrence)\u{1F}\(issue)\u{1F}\(fits)\u{1F}\(words)".utf8)
        func fnv(_ seed: UInt64) -> [UInt8] {
            var hash = seed
            for byte in input {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01B3
            }
            return (0 ..< 8).map { UInt8(truncatingIfNeeded: hash >> (UInt64($0) * 8)) }
        }
        let bytes = fnv(0xCBF2_9CE4_8422_2325) + fnv(0x8422_2325_CBF2_9CE4)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}
