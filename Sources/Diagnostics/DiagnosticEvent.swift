import Foundation

public enum DiagnosticLevel: String, Codable, Sendable {
    case debug
    case info
    case notice
    case warning
    case error
}

public struct DiagnosticEvent: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let level: DiagnosticLevel
    public let category: String
    public let name: String
    public let message: String
    public let metadata: [String: String]

    public init(
        timestamp: Date = Date(),
        level: DiagnosticLevel,
        category: String,
        name: String,
        message: String,
        metadata: [String: String] = [:],
    ) {
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.name = name
        self.message = message
        self.metadata = metadata
    }
}
