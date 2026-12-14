import OSLog

public enum DiagnosticCategory: String, Sendable {
    case app
    case codex
    case persistence
    case security
    case terminal
}

public struct CockpitLogger: Sendable {
    private let logger: Logger

    public init(category: DiagnosticCategory) {
        logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: category.rawValue)
    }

    public func log(_ event: DiagnosticEvent) {
        switch event.level {
        case .debug:
            logger.debug("\(event.name, privacy: .public): \(event.message, privacy: .private(mask: .hash))")
        case .info:
            logger.info("\(event.name, privacy: .public): \(event.message, privacy: .private(mask: .hash))")
        case .notice:
            logger.notice("\(event.name, privacy: .public): \(event.message, privacy: .private(mask: .hash))")
        case .warning:
            logger.warning("\(event.name, privacy: .public): \(event.message, privacy: .private(mask: .hash))")
        case .error:
            logger.error("\(event.name, privacy: .public): \(event.message, privacy: .private(mask: .hash))")
        }
    }
}
