import Foundation

/// Size and modification date of a file Claude or its hook appends to. While both stay, its content
/// is unchanged, so a reader may keep what it found in it last time.
public struct ClaudeFileStamp: Equatable, Sendable {
    public let size: UInt64
    public let modified: Date

    public init(size: UInt64, modified: Date) {
        self.size = size
        self.modified = modified
    }

    /// Nil for a missing or unreadable file.
    public static func of(_ url: URL) -> Self? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Self(size: size, modified: modified)
    }
}
