import CryptoKit
import Foundation

/// Queues a text of the Cockpit into an OpenCode session's own inbox instead of typing it into the tile
/// (F-A, `docs/qa/opencode-typed-enter-analysis.md`). A typed text was pasted without any readiness check
/// and confirmed with up to 90 Returns; one of them answered an open `question` form with "ja".
///
/// The documented route is `POST /api/session/{id}/prompt` (OpenCode 2.3.0, lab 17.11.2026):
/// * `delivery: "queue"` admits the text into the session inbox. An open form or a running turn keeps it
///   waiting there; it never answers a form and never steers a turn. Without it the server steers.
/// * `id` makes the admission idempotent: the same `msg_…` ID admitted twice stays one inbox entry, and a
///   second admission after the delivery answers the first record again without a new turn (lab
///   19.11.2026), so a retry after a lost answer cannot deliver the text twice.
///
/// The request goes in-process to the tile's own running service (`OpenCodeServiceClient`, lab 19.11.2026,
/// ADR 0039): the text is never in a process argument list and never in a file; without the tile's
/// registry nothing is sent.
public enum OpenCodeSessionPrompt {
    /// How long the service may take to admit the text. The queued admission answers at once; the deadline
    /// only bounds a hung service.
    public static let timeout: TimeInterval = 20

    /// The tile service's address and password, read from its own registry.
    typealias Service = OpenCodeServiceClient.Service

    /// A stable OpenCode message ID for one Cockpit text (`msg_` and 26 characters, like OpenCode's own).
    /// The same key always yields the same ID, which keeps every retry of that text idempotent.
    public static func messageID(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return "msg_ck" + digest.prefix(24)
    }

    /// The request body; nil for an empty text or an ID OpenCode would refuse.
    public static func body(text: String, messageID: String) -> Data? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, messageID.hasPrefix("msg_")
        else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: ["id": messageID, "text": text, "delivery": "queue"], options: [.sortedKeys],
        )
    }

    /// The running service of exactly this environment (`OpenCodeServiceClient.service`).
    static func service(environment: [String: String]) -> Service? {
        OpenCodeServiceClient.service(environment: environment)
    }

    /// The HTTP request for one queued text; nil when the session or body is not usable.
    static func request(
        text: String, messageID: String, sessionID: String, service: Service, timeout: TimeInterval,
    ) -> URLRequest? {
        guard OpenCodeServiceClient.usableSessionID(sessionID), let body = body(text: text, messageID: messageID)
        else { return nil }
        return OpenCodeServiceClient.post(
            path: "api/session/\(sessionID)/prompt", body: body, service: service, timeout: timeout,
        )
    }

    /// Whether the service's answer is the admission of exactly this message into the queue.
    public static func admitted(_ answer: String?, messageID: String) -> Bool {
        guard let data = answer?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = object["data"] as? [String: Any] else { return false }
        return entry["id"] as? String == messageID && entry["delivery"] as? String == "queue"
    }

    /// Blocking; call it off the main thread. Only a service the tile's registry already names may take
    /// a prompt: a new server would run `SessionRestart` and interrupt every turn and form on the account
    /// (F2). A stopped or unreadable registry sends nothing; the text waits.
    public static func serviceRunning(executable: URL, environment: [String: String], directory: URL) -> Bool {
        OpenCodeServiceCommand.state(executable: executable, environment: environment, directory: directory)
            == .running
    }

    /// Blocking; call it off the main thread, and only right after `serviceRunning` and the caller's own
    /// recheck (stop, binding). True only when the service admitted this message queued. False leaves the
    /// text with the caller, which keeps it waiting; it never falls back to typing. No process is started:
    /// `executable` and `directory` name the same tile as `serviceRunning`, and `environment` locates its
    /// service.
    public static func post(
        _ text: String, messageID: String, sessionID: String, executable _: URL, environment: [String: String],
        directory _: URL, timeout: TimeInterval = OpenCodeSessionPrompt.timeout,
    ) -> Bool {
        post(text, messageID: messageID, sessionID: sessionID, environment: environment, timeout: timeout)
    }

    /// `protocols` replaces the URL loading for tests only.
    static func post(
        _ text: String, messageID: String, sessionID: String, environment: [String: String],
        timeout: TimeInterval, protocols: [AnyClass]? = nil,
    ) -> Bool {
        guard let service = service(environment: environment),
              let request = Self.request(
                  text: text, messageID: messageID, sessionID: sessionID, service: service, timeout: timeout,
              ),
              let answer = OpenCodeServiceClient.send(request, timeout: timeout, protocols: protocols),
              answer.status == 200
        else { return false }
        return admitted(String(data: answer.data, encoding: .utf8), messageID: messageID)
    }
}
