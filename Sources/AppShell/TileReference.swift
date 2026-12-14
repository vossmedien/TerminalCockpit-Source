import CoreDomain
import Foundation

/// A tile reference as `cockpit_sessions` shows it: the full tile ID or the short ID it prints beside
/// the name (the first six characters, upper case). A short ID must name exactly one tile; two tiles
/// sharing it are refused instead of guessed, and an unknown reference names itself. Everyone who
/// takes a tile ID from a tool call resolves it here, so a short ID behaves the same everywhere.
enum TileReference {
    static let shortIDLength = 6

    /// The short form the session insight prints (`SessionInsightEntry.shortID`).
    static func shortID(_ id: SessionID) -> String {
        String(id.rawValue.uuidString.prefix(shortIDLength)).uppercased()
    }

    static func resolve(_ reference: String, among sessions: [WorkspaceSession]) throws -> SessionID {
        let text = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TileReferenceError.empty }
        if let uuid = UUID(uuidString: text) {
            guard let exact = sessions.first(where: { $0.id.rawValue == uuid }) else {
                throw TileReferenceError.unknown(text)
            }
            return exact.id
        }
        let short = text.uppercased()
        // Any prefix of the tile ID works, so a longer fragment (from a log or a note) resolves too.
        let matches = sessions.filter { $0.id.rawValue.uuidString.uppercased().hasPrefix(short) }
        switch matches.count {
        case 1: return matches[0].id
        case 0: throw TileReferenceError.unknown(text)
        default: throw TileReferenceError.ambiguous(short, matches.map(\.id.rawValue.uuidString))
        }
    }
}

enum TileReferenceError: LocalizedError, Equatable {
    case empty
    case unknown(String)
    case ambiguous(String, [String])

    var errorDescription: String? {
        switch self {
        case .empty:
            String(localized: "Keine Kachel-ID angegeben; nichts umgestellt.", bundle: .main)
        case let .unknown(reference):
            String(
                localized: "Keine Kachel \(reference). Nimm die ID oder source_session_id aus cockpit_sessions.",
                bundle: .main,
            )
        case let .ambiguous(reference, ids): Self.ambiguous(reference, ids)
        }
    }

    /// The candidates are joined outside the literal: a nested quoted separator inside the
    /// interpolation is not a localized-string shape the source scanner can read.
    private static func ambiguous(_ reference: String, _ ids: [String]) -> String {
        let candidates = ids.joined(separator: ", ")
        return String(localized: "\(reference) passt auf mehrere Kacheln (\(candidates)). ", bundle: .main)
            + String(localized: "Nimm die vollständige source_session_id; nichts umgestellt.", bundle: .main)
    }
}
