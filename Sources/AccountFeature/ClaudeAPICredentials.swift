import CoreDomain
import Foundation

/// Presence is not an authentication or balance check.
public enum ClaudeAPIKeyState: Equatable, Sendable {
    case missing
    case stored
    case unavailable
}

public protocol ClaudeAPICredentials: Sendable {
    func state(accountID: AccountID) throws -> ClaudeAPIKeyState
    func save(_ key: String, accountID: AccountID) throws
    func remove(accountID: AccountID) throws
}

public enum ClaudeAPICredentialError: LocalizedError {
    case invalidKey
    case missingAccount
    case missingKey
    case keychainUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidKey: "Der API-Schlüssel ist leer, zu lang oder enthält Leer-/Steuerzeichen."
        case .missingAccount: "Das ausgewählte Claude-API-Konto wurde entfernt."
        case .missingKey: "Für dieses Claude-API-Konto fehlt der Schlüssel."
        case .keychainUnavailable: "Der Schlüsselbund für dieses Claude-API-Konto ist nicht verfügbar."
        }
    }
}
