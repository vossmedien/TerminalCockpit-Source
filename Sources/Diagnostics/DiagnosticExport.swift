import Foundation

public struct DiagnosticExportPreview: Equatable, Sendable {
    public let eventCount: Int
    public let encodedBytes: Int
    public let categories: [String]
    public let oldestEvent: Date?
    public let newestEvent: Date?

    public init(
        eventCount: Int,
        encodedBytes: Int,
        categories: [String],
        oldestEvent: Date?,
        newestEvent: Date?,
    ) {
        self.eventCount = eventCount
        self.encodedBytes = encodedBytes
        self.categories = categories
        self.oldestEvent = oldestEvent
        self.newestEvent = newestEvent
    }
}

public protocol DiagnosticExportProviding: Sendable {
    func previewExport() async throws -> DiagnosticExportPreview
    func writeExport(to destinationURL: URL) async throws
}

struct DiagnosticExportBundle: Codable, Sendable {
    let formatVersion: Int
    let createdAt: Date
    let events: [DiagnosticEvent]
}
