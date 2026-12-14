import Foundation
import SessionInsightFeature

extension CockpitSessionInsight {
    /// Only on real change (TC#81): a tile's token depends on the key and its ID alone, but every insight run
    /// read each tile's token file and derived its token on the main actor. Tokens are written again when the
    /// set of tiles changes and at the latest after `SessionInsightSnapshot.rewriteInterval`, which also
    /// restores a token file removed from outside; in between the run reuses the hashes it published.
    @MainActor
    struct CapabilityTokens {
        var ids: [String]?
        var hashes: [String: String] = [:]
        var keyID: String?
        var writtenAt = Date.distantPast
        var write: @MainActor (inout [SessionInsightEntry]) -> String? = { SessionCapability.publish(entries: &$0) }

        mutating func publish(_ entries: inout [SessionInsightEntry], now: Date) -> String? {
            let current = entries.map(\.id)
            guard current != ids || now.timeIntervalSince(writtenAt) >= SessionInsightSnapshot.rewriteInterval
            else {
                for index in entries.indices {
                    entries[index].capabilityHash = hashes[entries[index].id]
                }
                return keyID
            }
            keyID = write(&entries)
            ids = current
            hashes = Dictionary(
                entries.compactMap { entry in entry.capabilityHash.map { (entry.id, $0) } },
                uniquingKeysWith: { first, _ in first },
            )
            writtenAt = now
            return keyID
        }
    }
}
