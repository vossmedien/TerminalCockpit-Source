import Foundation
import SessionInsightFeature

extension CockpitSessionInsight {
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
