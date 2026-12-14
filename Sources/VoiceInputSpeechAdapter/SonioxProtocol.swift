import Foundation

/// The Soniox real-time WebSocket protocol: the configuration sent first and the transcript
/// assembled from the token messages that come back.
enum SonioxProtocol {
    static let endpoint = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    static let model = "stt-rt-v6"
    static let sampleRate = 16000
    static let finalizeMessage = #"{"type":"finalize"}"#

    /// Soniox authenticates the connection itself; the key never travels in the start frame
    /// (Soniox refuses a key sent only there from 15 January 2027).
    static func authorizationHeaders(apiKey: String) -> [String: String] {
        ["Authorization": "Bearer \(apiKey)"]
    }

    /// Language hints from the chosen locale plus English for code terms; custom terms as context.
    static func configuration(localeIdentifier: String, terms: [String]) throws -> String {
        let language = Locale(identifier: localeIdentifier).language.languageCode?.identifier ?? "de"
        var hints = [language]
        if language != "en" {
            hints.append("en")
        }
        var object: [String: Any] = [
            "model": model,
            "audio_format": "pcm_s16le",
            "sample_rate": sampleRate,
            "num_channels": 1,
            "language_hints": hints,
            "enable_endpoint_detection": false,
        ]
        let cleaned = terms.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !cleaned.isEmpty {
            object["context"] = ["terms": Array(cleaned.prefix(200))]
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let text = String(bytes: data, encoding: .utf8) else { throw SonioxConfigurationError.encoding }
        return text
    }
}

enum SonioxConfigurationError: Error {
    case encoding
}

/// Final tokens accumulate; non-final tokens are the live tail that may still change.
struct SonioxTranscript: Equatable {
    private(set) var finalText = ""
    private(set) var pendingText = ""
    private(set) var isFinished = false
    private(set) var errorMessage: String?

    var text: String {
        (finalText + pendingText).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func apply(_ message: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any] else {
            return
        }
        if let error = object["error_message"] as? String ?? (object["error_code"].map { "\($0)" }) {
            errorMessage = error
        }
        var pending = ""
        for token in object["tokens"] as? [[String: Any]] ?? [] {
            guard let text = token["text"] as? String, !Self.isMarker(text) else { continue }
            if token["is_final"] as? Bool == true {
                finalText += text
            } else {
                pending += text
            }
        }
        pendingText = pending
        if object["finished"] as? Bool == true {
            isFinished = true
            pendingText = ""
        }
    }

    /// Soniox marks endpoints and manual finalization with special tokens such as "<fin>".
    private static func isMarker(_ text: String) -> Bool {
        text.hasPrefix("<") && text.hasSuffix(">")
    }
}
