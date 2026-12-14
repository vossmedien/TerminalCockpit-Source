import Foundation
import UserNotifications

extension CompanionNotificationLedger {
    /// Called only for a question already present in the authoritative alerts snapshot.
    @MainActor
    func submit(
        _ request: UNNotificationRequest, item: String, occurrence: String,
        add: @MainActor (UNNotificationRequest) async throws -> Void, remove: (String) -> Void,
        finalize: (_ effect: () throws -> Bool) throws -> Bool = { try $0() },
    ) async throws -> Bool {
        var pending: Claim?
        _ = try finalize { pending = try claim(item: item, occurrence: occurrence); return true }
        guard let claim = pending else {
            return try finalize { try isHandled(item: item, occurrence: occurrence) }
        }
        defer { try? release(claim) }
        guard try isCurrent(claim) else { return false }
        // A late obsolete add removes only its own attempt, never a newer page/claim.
        let owned = UNNotificationRequest(
            identifier: request.identifier + "." + claim.owner.uuidString, content: request.content,
            trigger: request.trigger,
        )
        do {
            try await add(owned)
            if try finalize({ try complete(claim) }) {
                return true
            }
        } catch {
            remove(owned.identifier)
            throw error
        }
        remove(owned.identifier)
        return false
    }
}
