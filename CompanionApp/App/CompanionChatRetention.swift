import CompanionAPI
import Foundation

/// Limits resolved local echoes, never pending/unknown messages. This is not an upload queue.
enum CompanionChatRetention {
    static let settledLimit = 30
    /// Thirty JPEGs at the 600KB protocol limit need 18MB; leave headroom for unresolved messages.
    static let maximumBytes = 32 * 1024 * 1024

    /// Display selection only. A pending Mac file acknowledgement never becomes a mobile retry.
    /// The Mac already splits its mirror into 50 conversation lines and 20 notices; applying one
    /// global window here let notices evict the conversation again (26.10.2026).
    static func visibleMirrors(
        _ messages: [CompanionChatMessage], conversationLimit: Int = 50, noticeLimit: Int = 20,
    ) -> [CompanionChatMessage] {
        let conversation = messages.filter { !$0.isInformational }
        let notices = messages.filter { $0.isInformational && $0.workerReportAwaitingAcknowledgement != true }
        var kept = Set(conversation.suffix(max(0, conversationLimit)).map(\.messageID))
        kept.formUnion(notices.suffix(max(0, noticeLimit)).map(\.messageID))
        // An unacknowledged original report survives both windows; the Mac waits for its verdict.
        kept.formUnion(messages.filter { $0.workerReportAwaitingAcknowledgement == true }.map(\.messageID))
        return messages.filter { kept.contains($0.messageID) }
    }

    static func isSettled(_ entry: OutgoingChat) -> Bool {
        guard !entry.uploadInFlight, let receipt = entry.verdict,
              entry.matches(receipt), receipt.waitsForFreeInput != true,
              receipt.receipt?.isUnresolved != true else { return false }
        if entry.isProjectChat, entry.isLeadMessage != true, receipt.outcome == .executed, receipt.receipt == nil {
            return false
        }
        switch receipt.outcome {
        case .executed: return receipt.reason == nil
        case .rejected: return receipt.reason != nil && receipt.reason != .alreadyProcessed
        }
    }

    static func retained(_ entries: [OutgoingChat]) -> [OutgoingChat] {
        let settled = Set(entries.filter(isSettled).suffix(settledLimit).map(\.id))
        return entries.filter { !isSettled($0) || settled.contains($0.id) }
    }

    static func validate(_ entries: [OutgoingChat]) throws {
        try validateIdentities(entries)
        var remaining = maximumBytes
        for entry in entries {
            for size in [entry.text.utf8.count, entry.image?.count ?? 0] {
                guard size <= remaining else { throw Failure.capacity }
                remaining -= size
            }
        }
    }

    static func validateIdentities(_ entries: [OutgoingChat]) throws {
        guard Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.plannedCommandID)).count == entries.count else { throw Failure.unavailable }
    }

    static func validatePreservation(
        previous: [OutgoingChat],
        candidate: [OutgoingChat],
        retained: [OutgoingChat],
    ) throws {
        let retainedIDs = Set(retained.map(\.id))
        let candidates = Dictionary(uniqueKeysWithValues: candidate.map { ($0.id, $0) })
        for old in previous {
            guard let updated = candidates[old.id] else { continue }
            guard updated.targetBinding == old.targetBinding, updated.projectRequest == old.projectRequest,
                  updated.deviceName == old.deviceName,
                  updated.chatAction == old.chatAction else {
                throw Failure.unavailable
            }
        }
        for old in previous where !isSettled(old) && !retainedIDs.contains(old.id) {
            guard let updated = candidates[old.id], updated.plannedCommandID == old.plannedCommandID,
                  isSettled(updated) else { throw Failure.unavailable }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case capacity, unavailable

        var errorDescription: String? {
            switch self {
            case .capacity:
                String(
                    localized: "Nicht gesendet – der lokale Chatverlauf ist voll. Offene Nachrichten bleiben erhalten.",
                )
            case .unavailable:
                String(
                    localized: "Nicht gesendet – Chatverlauf nicht verfügbar. Entwurf und Bild bleiben erhalten.",
                )
            }
        }
    }
}
