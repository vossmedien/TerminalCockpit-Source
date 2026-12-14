import Foundation

/// A process-lifetime capability. Keep it out of snapshots, settings and diagnostics;
/// only the owning runtime's private capability file may retain it for reattachment.
public struct CodexManagedServerEndpoint: Sendable {
    public static let tokenEnvironmentKey = "TERMINAL_COCKPIT_REMOTE_TOKEN"

    public let url: URL
    public let bearerToken: String
    public let runtimeIdentifier: String

    public init(url: URL, bearerToken: String, runtimeIdentifier: String) {
        self.url = url
        self.bearerToken = bearerToken
        self.runtimeIdentifier = runtimeIdentifier
    }

    public var arguments: [String] {
        ["--remote", url.absoluteString, "--remote-auth-token-env", Self.tokenEnvironmentKey]
    }

    public var environment: [String: String] {
        [Self.tokenEnvironmentKey: bearerToken]
    }
}

public enum CodexManagedServerError: Error, LocalizedError, Sendable {
    case unavailable
    case retainedConnectionLost
    case invalidAnnouncement
    case privateDirectory
    case startUnconfirmed

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            String(localized: "Die gemeinsame Codex-Laufzeit ist nicht erreichbar.", bundle: .main)
        case .retainedConnectionLost:
            String(
                localized: "Verbindungsdaten fehlen. Thread und Ziel sind erhalten. Vor Neustart Arbeit prüfen.",
                bundle: .main,
            )
        case .invalidAnnouncement:
            String(localized: "Diese Codex-Version meldet keine sichere lokale Verbindung.", bundle: .main)
        case .privateDirectory:
            String(localized: "Der private Codex-Verbindungsordner konnte nicht angelegt werden.", bundle: .main)
        case .startUnconfirmed:
            String(
                localized: "Der ursprüngliche Start ist unbestätigt. Zuerst die ursprüngliche Reservierung abgleichen.",
                bundle: .main,
            )
        }
    }
}
