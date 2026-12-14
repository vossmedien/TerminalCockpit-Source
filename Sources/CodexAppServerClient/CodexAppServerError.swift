import Foundation

public enum CodexAppServerError: LocalizedError, Equatable, Sendable {
    case processLaunch(String)
    case transportClosed(Int32?)
    case frameTooLarge(maximumBytes: Int, observedBytes: Int)
    case incompleteMessage(byteCount: Int)
    case invalidMessage(String)
    case server(code: Int, message: String)
    case requestTimedOut(method: String)
    case requestCancelled(method: String)
    case notInitialized
    case invalidRemoteEndpoint
    case invalidBearerToken
    case webSocketConnectionFailed
    case webSocketSendQueueFull
    case webSocketSendTimedOut
    case notServerRequest

    public var errorDescription: String? {
        switch self {
        case let .processLaunch(message): return String(
                localized: "App-Server konnte nicht starten: \(message)",
                bundle: .main,
            )
        case let .transportClosed(status):
            let statusText = status.map(String.init)
                ?? String(localized: "unbekannt", bundle: .main)
            return String(
                localized: "App-Server-Transport beendet (Status \(statusText)).",
                bundle: .main,
            )
        case let .frameTooLarge(maximumBytes, observedBytes): return String(
                localized: "App-Server-Nachricht ist zu groß (\(observedBytes) von höchstens \(maximumBytes) Bytes).",
                bundle: .main,
            )
        case let .incompleteMessage(byteCount): return String(
                localized: "App-Server-Transport endete mit einer unvollständigen Nachricht (\(byteCount) Bytes).",
                bundle: .main,
            )
        case let .invalidMessage(message): return String(
                localized: "Ungültige App-Server-Nachricht: \(message)",
                bundle: .main,
            )
        case let .server(code, message): return String(
                localized: "App-Server-Fehler \(code): \(message)",
                bundle: .main,
            )
        case let .requestTimedOut(method):
            return String(localized: "Zeitüberschreitung für \(method).", bundle: .main)
        case let .requestCancelled(method): return String(
                localized: "Anfrage \(method) wurde abgebrochen.",
                bundle: .main,
            )
        case .notInitialized:
            return String(localized: "App-Server-Verbindung ist nicht initialisiert.", bundle: .main)
        case .invalidRemoteEndpoint:
            return String(localized: "WebSocket-Endpunkt muss ws://127.0.0.1 mit Port verwenden.", bundle: .main)
        case .invalidBearerToken:
            return String(localized: "WebSocket-Capability-Token ist ungültig.", bundle: .main)
        case .webSocketConnectionFailed:
            return String(localized: "Lokale WebSocket-Verbindung zum App-Server ist fehlgeschlagen.", bundle: .main)
        case .webSocketSendQueueFull:
            return String(localized: "WebSocket-Sendewarteschlange ist voll.", bundle: .main)
        case .webSocketSendTimedOut:
            return String(localized: "Zeitüberschreitung beim WebSocket-Senden.", bundle: .main)
        case .notServerRequest:
            return String(localized: "Die App-Server-Nachricht erwartet keine Antwort.", bundle: .main)
        }
    }
}
