import Foundation
import TerminalHostProtocol

public enum HostClientError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unavailable
    case launchFailed(Int32)
    case incompatibleVersion(Int)
    case existingSessionLookupUnsupported
    case rejected(String)
    /// The host spawned nothing and queued this start until its resources admit it.
    case startWaiting(HostStartTicket)
    /// The host spawned nothing: the start's reservation ended before its begin.
    case startCancelled(HostStartTicket)

    /// The host provably started no process for this request.
    public var spawnedNothing: Bool {
        switch self {
        case .startWaiting, .startCancelled: true
        default: false
        }
    }

    public var description: String {
        switch self {
        case .unavailable: "PTY host unavailable"
        case let .launchFailed(code): "PTY host launch failed (\(code))"
        case let .incompatibleVersion(version): "PTY host speaks protocol \(version)"
        case .existingSessionLookupUnsupported: "PTY host does not support existing-only reopen"
        case let .rejected(reason): "PTY host rejected request: \(reason)"
        case let .startWaiting(ticket): "PTY host queued the start: \(ticket.reason ?? "waiting for host resources")"
        case let .startCancelled(ticket): "PTY host started nothing: \(ticket.reason ?? "reservation ended")"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            String(
                localized: "Der Terminal-Host ist nicht erreichbar. Die Sitzung wurde nicht neu gestartet.",
                bundle: .main,
            )
        case let .launchFailed(code):
            String(localized: "Der Terminal-Host konnte nicht gestartet werden (\(code)).", bundle: .main)
        case let .incompatibleVersion(version):
            String(
                localized: "Der laufende Terminal-Host verwendet eine inkompatible Version (\(version)).",
                bundle: .main,
            )
        case .existingSessionLookupUnsupported:
            String(
                localized: "Der laufende Terminal-Host unterstützt Wiederanhängen ohne neue Persistenz noch nicht.",
                bundle: .main,
            )
        case let .rejected(reason):
            String(localized: "Der Terminal-Host hat die Anfrage abgelehnt: \(reason)", bundle: .main)
        case let .startWaiting(ticket):
            Self.queuedDescription(ticket.reason ?? "-")
        case let .startCancelled(ticket):
            Self.cancelledDescription(ticket.reason ?? "-")
        }
    }

    private static func queuedDescription(_ reason: String) -> String {
        String(localized: "Der Start wartet auf Host-Ressourcen (\(reason)); nichts gestartet.", bundle: .main)
    }

    private static func cancelledDescription(_ reason: String) -> String {
        String(localized: "Nichts gestartet: Die Host-Reservierung endete vor dem Start (\(reason)).", bundle: .main)
    }
}
