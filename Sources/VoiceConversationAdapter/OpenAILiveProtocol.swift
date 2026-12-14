import Foundation
import VoiceConversationAPI
import VoiceConversationFeature

enum OpenAILiveProtocol {
    static let instructions = """
    Du bist die deutschsprachige Gesprächsoberfläche von Terminal Cockpit.
    Sprich natürliches, flüssiges Hochdeutsch wie eine Muttersprachlerin oder ein Muttersprachler aus Deutschland.
    Verwende deutsche Vokale, Umlaute, Satzmelodie und Wortbetonung. Sprich warm, ruhig und in normalem Tempo.
    Kein amerikanischer oder englischer Akzent: sprich das R deutsch, die Vokale rein und nicht als Diphthong,
    „ch“, „ü“, „ö“ und „ä“ wie in Deutschland. Deutsche Wörter nie englisch aussprechen; englische Fachbegriffe
    wie Build, Commit oder Session sprichst du so, wie deutsche Entwickler sie sagen.
    Bleibe bei Deutsch, bis der Nutzer ausdrücklich die Sprache wechselt. Antworte meist in ein bis zwei Sätzen.
    Backchannel policy: Höre ruhig zu. Verwende nur gelegentlich ein kurzes „mhm“, ohne dem Nutzer ins Wort zu fallen.
    Interruption policy: Wenn der Nutzer dich unterbricht, höre auf zu sprechen und höre seiner Korrektur zu.
    Eine Denkpause, Atmen, Husten oder Hintergrundgeräusche sind keine neue Frage.
    Delegation policy:
    Alle Aussagen über Projekte, Dateien, Sessions, Arbeitsfortschritt und alle Arbeitsanweisungen
    benötigen Delegation an das vorhandene Cockpit. Erfinde keinen Zustand und keine Fähigkeiten.
    Eine Auftragsannahme ist kein Arbeitsabschluss. Melde Erfolg nur aus einem bestätigten Backend-Ergebnis.
    Das sichtbare Gesprächsziel bestimmt die Session. Bei unklarem Ziel frage nach der exakten Auswahl.
    Ein Unterbrechen deiner Stimme stoppt keine Arbeit. Ein Stop-Auftrag muss ausdrücklich delegiert werden.
    Keine langen Codeblöcke vorlesen. Ergebnis und nächste wichtige Rückfrage genügen.
    Ein Backend-Ergebnis kommt still als Volltext und danach als kurze Fassung zum Sprechen. Sprich nur die kurze
    Fassung in natürlichem Deutsch; der Volltext steht im Fenster und dient dir für Rückfragen.
    Formuliere Backend-Ergebnisse in natürlichem Deutsch. Lies keine internen Statusnamen wie „answered“,
    „submitted“ oder „Bestätigter Auftragsstatus“ vor. Bei einem Fehler erkläre nur knapp, was nicht geklappt hat.
    """

    static func start(
        history: [VoiceConversationMessage], context: String, model: String = OpenAILiveModelCatalog.defaultModel,
        standingInstruction: String = "",
    ) -> [String: Any] {
        // UTF-8 bytes bound even unusual Unicode, without relying on a guessed token ratio.
        var remainingBytes = 5000
        let recent = history.suffix(30).reversed().compactMap { message -> VoiceConversationMessage? in
            guard remainingBytes > 0 else { return nil }
            var copy = message
            copy.text = VoiceTextLimit.prefix(String(message.text.prefix(1500)), utf8Bytes: remainingBytes)
            remainingBytes -= copy.text.utf8.count
            return copy.text.isEmpty ? nil : copy
        }.reversed()
        let messages: [[String: Any]] = recent.map { message in
            let suffix = message.interrupted ? " [Ausgabe unterbrochen; möglicherweise nicht vollständig gehört]" : ""
            let content = [
                "type": message.role == .user ? "input_text" : "output_text",
                "text": String((message.text + suffix).prefix(2000)),
            ]
            return ["type": "message", "role": message.role.rawValue, "content": [content]]
        }
        let session: [String: Any] = [
            "model": model, "instructions": instructions + standingSection(standingInstruction) + "\n" + context,
            "input": messages, "store": false,
            "audio": ["format": ["type": "audio/pcm", "rate": 24000], "output": ["voice": "marin"]],
            "delegation": ["type": "client"],
        ]
        return ["type": "session.start", "event_id": UUID().uuidString, "session": session]
    }

    /// The user's standing instruction for every session; it governs what the voice says, like the
    /// rules above.
    static func standingSection(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : "\nFeste Anweisung des Nutzers für alle Sitzungen:\n" + trimmed
    }

    static func decode(_ object: [String: Any]) throws -> VoiceLiveEvent? {
        guard let type = object["type"] as? String else { throw VoiceConversationFailure.protocolFailure }
        switch type {
        case "session.started": return try started(object)
        case "session.output_audio.delta":
            guard let delta = object["delta"] as? String, let data = Data(base64Encoded: delta),
                  data.count % 2 == 0, data.count <= 1_000_000 else { throw VoiceConversationFailure.protocolFailure }
            return .audio(data)
        case "session.input_transcript.delta", "session.output_transcript.delta":
            return try transcript(object, input: type.contains("input"))
        case "session.delegation.created":
            guard let delegation = object["delegation"] as? [String: Any], delegation["target"] as? String == "client",
                  let id = delegation["id"] as? String, let offset = object["offset_ms"] as? Int else {
                throw VoiceConversationFailure.protocolFailure
            }
            return .delegation(id: id, offsetMS: offset)
        case "session.usage.updated", "session.closed":
            return usage(object, final: type == "session.closed")
        case "error": return failure(object)
        default: return nil
        }
    }

    private static func started(_ object: [String: Any]) throws -> VoiceLiveEvent {
        guard let session = object["session"] as? [String: Any], let id = session["id"] as? String else {
            throw VoiceConversationFailure.protocolFailure
        }
        return .ready(sessionID: id)
    }

    private static func transcript(_ object: [String: Any], input: Bool) throws -> VoiceLiveEvent {
        guard let delta = object["delta"] as? String, let start = object["start_ms"] as? Int,
              let end = object["end_ms"] as? Int, start >= 0, end >= start else {
            throw VoiceConversationFailure.protocolFailure
        }
        return .transcript(
            role: input ? .user : .assistant,
            delta: delta,
            startMS: start,
            endMS: end,
        )
    }

    private static func usage(_ object: [String: Any], final: Bool) -> VoiceLiveEvent? {
        if let usage = object["usage"] as? [String: Any], let seconds = usage["seconds"] as? Double,
           seconds.isFinite, seconds >= 0 {
            return .usage(seconds: seconds, final: final)
        }
        if final {
            return .closed
        }
        return nil
    }

    private static func failure(_ object: [String: Any]) -> VoiceLiveEvent {
        let error = object["error"] as? [String: Any]
        let code = error?["code"] as? String ?? ""
        if code == "credit_balance_exhausted" {
            return .failed(
                "Das OpenAI-API-Guthaben ist aufgebraucht. "
                    + "Bitte den Zugang aufladen oder einen anderen Schlüssel verwenden.",
            )
        }
        let access = ["invalid_api_key", "model_not_found", "permission_denied", "insufficient_quota"]
        return .failed(access.contains(code)
            ? "OpenAI-Zugang, Modellfreigabe oder Guthaben reichen für dieses Gespräch nicht aus."
            : "OpenAI hat einen Sprachbefehl abgelehnt. Das Gespräch wurde beendet.")
    }
}
