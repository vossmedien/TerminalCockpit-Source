import CoreDomain
import Foundation

/// Transcript scans parse many timestamps per tick; `RFC3339Timestamp` parses Claude's shape
/// without ICU, so concurrent scans of different sessions no longer queue on one lock.
enum ClaudeTranscriptDate {
    static func parse(_ text: String, allowsWholeSeconds: Bool = false) -> Date? {
        RFC3339Timestamp.date(text, fractional: true, wholeSeconds: allowsWholeSeconds)
    }
}
