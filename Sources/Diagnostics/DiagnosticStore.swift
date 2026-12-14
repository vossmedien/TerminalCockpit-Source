import Foundation

public actor DiagnosticStore: DiagnosticExportProviding {
    public nonisolated let directory: URL
    private let files: DiagnosticLogFiles
    private let redactor: SensitiveValueRedactor
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        directory: URL,
        maximumFileBytes: Int = 1_048_576,
        maximumArchives: Int = 3,
        redactor: SensitiveValueRedactor = .init(),
    ) throws {
        self.directory = directory
        files = try DiagnosticLogFiles(
            directory: directory,
            maximumFileBytes: maximumFileBytes,
            maximumArchives: maximumArchives,
        )
        self.redactor = redactor
        encoder = JSONEncoder()
        decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    public func record(_ event: DiagnosticEvent) throws {
        var data = try encoder.encode(sanitize(event))
        data.append(0x0A)
        try files.append(line: data)
    }

    public func previewExport() async throws -> DiagnosticExportPreview {
        let events = try loadEvents()
        let data = try encodeExport(events)
        return DiagnosticExportPreview(
            eventCount: events.count,
            encodedBytes: data.count,
            categories: Array(Set(events.map(\.category))).sorted(),
            oldestEvent: events.map(\.timestamp).min(),
            newestEvent: events.map(\.timestamp).max(),
        )
    }

    public func writeExport(to destinationURL: URL) async throws {
        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try encodeExport(loadEvents()).write(to: destinationURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
    }
}

private extension DiagnosticStore {
    func sanitize(_ event: DiagnosticEvent) -> DiagnosticEvent {
        DiagnosticEvent(
            timestamp: event.timestamp,
            level: event.level,
            category: String(redactor.redact(event.category).prefix(80)),
            name: String(redactor.redact(event.name).prefix(120)),
            message: String(redactor.redact(event.message).prefix(4096)),
            metadata: redactor.redact(event.metadata),
        )
    }

    func loadEvents() throws -> [DiagnosticEvent] {
        var result: [DiagnosticEvent] = []
        for url in files.urlsOldestFirst where FileManager.default.fileExists(atPath: url.path) {
            let lines = try Data(contentsOf: url).split(separator: 0x0A)
            result += try lines.map { try decoder.decode(DiagnosticEvent.self, from: Data($0)) }
        }
        return result.map(sanitize)
    }

    func encodeExport(_ events: [DiagnosticEvent]) throws -> Data {
        try encoder.encode(DiagnosticExportBundle(formatVersion: 1, createdAt: Date(), events: events))
    }
}
