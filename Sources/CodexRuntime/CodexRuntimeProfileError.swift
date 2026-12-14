import Foundation

/// Security failures while preparing an isolated Codex runtime profile.
public enum CodexRuntimeProfileError: LocalizedError, Equatable {
    case missingCredentials(URL)
    case unexpectedCredentialsLink(URL)
    case unsafeCredentialsFile(URL)
    case unsafeDirectory(URL)
    case unsafeDirectoryLink(URL)

    public var errorDescription: String? {
        switch self {
        case let .missingCredentials(url):
            String(localized: "Im Codex-Profil fehlen die offiziellen Credentials: \(url.path).", bundle: .main)
        case let .unexpectedCredentialsLink(url):
            String(localized: "Unerwarteter Credentials-Link bei \(url.path).", bundle: .main)
        case let .unsafeCredentialsFile(url):
            String(
                localized: "Die Credentials-Datei ist kein privates reguläres Benutzerfile: \(url.path).",
                bundle: .main,
            )
        case let .unsafeDirectory(url):
            String(
                localized: "Das Profilverzeichnis ist kein privates reguläres Benutzerverzeichnis: \(url.path).",
                bundle: .main,
            )
        case let .unsafeDirectoryLink(url):
            String(
                localized: "Ein privates Profilverzeichnis darf kein symbolischer Link sein: \(url.path).",
                bundle: .main,
            )
        }
    }
}
