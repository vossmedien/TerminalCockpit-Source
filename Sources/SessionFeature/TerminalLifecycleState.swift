import Foundation

public enum TerminalLifecycleState: Equatable, Sendable {
    case idle
    case starting
    case running(processIdentifier: Int32)
    case stopping(processIdentifier: Int32?)
    case exited(code: Int32?, requested: Bool)
    case failed(TerminalLifecycleFailure)

    public var isInteractive: Bool {
        if case .running = self {
            return true
        }
        return false
    }
}

public struct TerminalLifecycleFailure: Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

public enum TerminalLifecycleError: Error, Equatable, LocalizedError, Sendable {
    case busy
    case missingRestartConfiguration
    case stopTimedOut

    public var errorDescription: String? {
        switch self {
        case .busy: String(localized: "Die Terminalsession führt bereits eine Lifecycle-Aktion aus.", bundle: .main)
        case .missingRestartConfiguration: String(
                localized: "Für diese Terminalsession ist kein Neustartplan vorhanden.",
                bundle: .main,
            )
        case .stopTimedOut: String(
                localized: "Der Terminalprozess konnte nicht vollständig beendet werden.",
                bundle: .main,
            )
        }
    }
}
