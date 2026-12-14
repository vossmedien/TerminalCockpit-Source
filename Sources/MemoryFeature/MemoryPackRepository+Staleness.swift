import Foundation

extension MemoryPackRepository {
    /// Staleness of a note's content, or nil when it declares no `covers`.
    func staleness(of content: String) -> MemoryStaleness? {
        guard let declaration = MemoryCoversDeclaration.parse(content) else { return nil }
        guard let coversRoot else { return MemoryStaleness(stale: true, reason: "no-repository") }
        return MemoryCoversResolver(base: coversRoot).staleness(for: declaration)
    }
}
