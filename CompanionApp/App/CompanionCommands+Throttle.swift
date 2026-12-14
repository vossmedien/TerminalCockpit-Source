import CloudKit
import CloudKitCompanionAdapter
import CompanionAPI
import Foundation

/// CloudKit kept refusing a command until the patience ran out; nothing of it was stored.
struct CompanionCommandThrottled: Error {
    static var text: String {
        String(localized: "Nicht gesendet – iCloud lässt gerade nichts durch. Bitte gleich erneut senden.")
    }
}

extension CompanionCommands {
    private static let throttleDelayWithoutHint: TimeInterval = 5
    private static let longestThrottleDelay: TimeInterval = 30

    /// A refusal for load stores nothing, and the Mac takes a command ID once, so the same command
    /// goes again when CloudKit says. On a fresh app start cloudd refuses for about 5 s after the
    /// burst of reads, which ended a message as "unclear" although it had never left the phone.
    /// `throttlePatience` is long enough for CloudKit's usual pauses, well inside a command's lifetime.
    /// What the direct lane already carried may have reached the Mac: that ends as uncertain, never as
    /// "send again", because a second send has a new ID and would run twice.
    func saveWaitingOutThrottle(_ command: CompanionCommand) async throws {
        let item = try CompanionEnvelope.encode(command)
        let deadline = Date().addingTimeInterval(throttlePatience)
        while true {
            do {
                try await sync.transport.save([item])
                return
            } catch {
                guard let delay = Self.throttleDelay(after: error) else { throw error }
                guard Date().addingTimeInterval(delay) < deadline else {
                    throw wentAhead(item) ? error : CompanionCommandThrottled()
                }
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func wentAhead(_ item: CompanionEnvelope) -> Bool {
        (sync.transport as? CompanionLaneTransport)?.wentAhead(item) == true
    }

    /// Nil for every other failure: a timeout may have stored the record, so it stays uncertain.
    static func throttleDelay(after error: Error) -> TimeInterval? {
        guard let error = error as? CKError,
              [.requestRateLimited, .zoneBusy, .serviceUnavailable].contains(error.code) else { return nil }
        return min(error.retryAfterSeconds ?? throttleDelayWithoutHint, longestThrottleDelay)
    }
}
