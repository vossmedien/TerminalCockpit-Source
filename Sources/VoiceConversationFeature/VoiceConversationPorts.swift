import Foundation
import VoiceConversationAPI

public enum VoiceLiveEvent: Sendable {
    case ready(sessionID: String)
    case audio(Data)
    case transcript(role: VoiceConversationMessage.Role, delta: String, startMS: Int, endMS: Int)
    case delegation(id: String, offsetMS: Int)
    case usage(seconds: Double, final: Bool)
    case closed
    case failed(String)
}

@MainActor
public protocol VoiceLiveTransport: AnyObject {
    var onEvent: (@MainActor (VoiceLiveEvent) -> Void)? { get set }
    func connect(history: [VoiceConversationMessage], context: String) async throws
    func sendAudio(_ data: Data) async throws
    func setMuted(_ muted: Bool) async throws
    func sendContext(_ text: String, delegationID: String?, speak: Bool) async throws
    func close() async
}

@MainActor
public protocol VoiceDuplexAudio: AnyObject {
    var onInput: (@MainActor (Data, Float) -> Void)? { get set }
    var onPlayback: (@MainActor (Bool) -> Void)? { get set }
    var onInterruption: (@MainActor (String) -> Void)? { get set }
    func start() async throws
    func play(_ data: Data) throws
    func interruptPlayback()
    func setMuted(_ muted: Bool)
    func stop()
    /// Why spoken answers may not be heard (a muted or silent output), for the conversation window.
    var outputNotice: String? { get }
    /// A short tone through the answer path, so a silent output shows before the first answer.
    func playCue()
}

public extension VoiceDuplexAudio {
    var outputNotice: String? {
        nil
    }

    func playCue() {}
}

/// The cloud lease serializes active audio across devices and carries only text recovery state.
@MainActor
public protocol VoiceConversationSynchronizing: AnyObject {
    func acquire(local: VoiceConversationRecord) async throws -> VoiceConversationRecord
    func update(_ record: VoiceConversationRecord) async throws
    func release(_ record: VoiceConversationRecord) async
}

public enum VoiceConversationFailure: LocalizedError, Sendable {
    case missingCredential, unavailable, microphoneDenied, audioUnavailable, protocolFailure, connectionLost
    case credentialUnavailable
    case providerRejected(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredential: "Für die Sprachunterhaltung fehlt ein OpenAI-API-Schlüssel in den Einstellungen."
        case .credentialUnavailable: "Der Schlüsselbund ist derzeit nicht erreichbar. Bitte später erneut prüfen."
        case .unavailable: "Die Sprachverbindung ist für diesen Zugang nicht verfügbar."
        case .microphoneDenied: "Der Mikrofonzugriff ist nicht erlaubt."
        case .audioUnavailable: "Das Audiogerät ist nicht verfügbar."
        case .protocolFailure: "Die Sprachverbindung hat eine ungültige Antwort geliefert."
        case .connectionLost: "Die Sprachverbindung wurde getrennt. Bereits übergebene Aufträge laufen weiter."
        case let .providerRejected(message): message
        }
    }
}
