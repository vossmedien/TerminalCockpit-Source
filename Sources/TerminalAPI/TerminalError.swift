import Foundation

/// Typed validation and lifecycle failures exposed by `TerminalSession`.
public enum TerminalError: Error, Equatable, LocalizedError, Sendable {
    case executableIsNotAbsolute
    case executableIsMissing(String)
    case executableIsNotRunnable(String)
    case workingDirectoryIsNotAbsolute
    case workingDirectoryIsMissing(String)
    case invalidArgument(Int)
    case tooManyArguments(Int)
    case invalidEnvironmentKey(String)
    case invalidEnvironmentValue(String)
    case environmentIsTooLarge
    case invalidScrollback(Int)
    case alreadyRunning
    case notRunning
    case refreshUnavailable
    case workRestricted(String)

    public var errorDescription: String? {
        switch self {
        case .executableIsNotAbsolute:
            String(localized: "Der Pfad zur ausführbaren Datei ist nicht absolut.", bundle: .main)
        case let .executableIsMissing(path):
            String(localized: "Die ausführbare Datei fehlt: \(path)", bundle: .main)
        case let .executableIsNotRunnable(path):
            String(localized: "Die Datei ist nicht ausführbar: \(path)", bundle: .main)
        case .workingDirectoryIsNotAbsolute:
            String(localized: "Der Arbeitsordnerpfad ist nicht absolut.", bundle: .main)
        case let .workingDirectoryIsMissing(path):
            String(localized: "Der Arbeitsordner fehlt: \(path)", bundle: .main)
        case let .invalidArgument(index):
            String(
                localized: "Terminalargument \(index) enthält ungültige oder übergroße Daten.",
                bundle: .main,
            )
        case let .tooManyArguments(count):
            String(localized: "Der Prozessstart enthält zu viele Argumente: \(count)", bundle: .main)
        case let .invalidEnvironmentKey(key):
            String(localized: "Der Environment-Schlüssel ist ungültig: \(key)", bundle: .main)
        case let .invalidEnvironmentValue(key):
            String(
                localized: "Der Environment-Wert für \(key) ist ungültig oder zu groß.",
                bundle: .main,
            )
        case .environmentIsTooLarge:
            String(localized: "Das Environment überschreitet die sichere Startgrenze.", bundle: .main)
        case let .invalidScrollback(lines):
            String(localized: "Die Scrollback-Grenze ist ungültig: \(lines)", bundle: .main)
        case .alreadyRunning:
            String(localized: "In dieser Terminaloberfläche läuft bereits ein Prozess.", bundle: .main)
        case .notRunning:
            String(localized: "Es läuft kein Terminalprozess.", bundle: .main)
        case .refreshUnavailable:
            String(localized: "Diese Terminaloberfläche unterstützt kein Neuzeichnen.", bundle: .main)
        case let .workRestricted(reason): reason
        }
    }
}
