import CoreDomain
import Foundation

extension OrchestrationChatMessage {
    /// The session a message belongs to when it did not happen in this chat; older messages
    /// carry it only in their "@Session: …" prefix.
    var displayOrigin: String? {
        if let sessionOrigin {
            return sessionOrigin
        }
        guard role == .user, text.hasPrefix("@") else { return nil }
        let head = text.dropFirst().prefix(160)
        if let range = head.range(of: " möchte abgeben (") {
            return String(head[..<range.lowerBound])
        }
        if let colon = head.range(of: ": ") {
            return String(head[..<colon.lowerBound])
        }
        return nil
    }

    /// The text without the "@Session: " prefix its origin already names.
    var displayText: String {
        guard let origin = displayOrigin, text.hasPrefix("@\(origin): ") else { return ownText }
        return String(text.dropFirst(origin.count + 3))
    }

    /// Saved watchdog lines stay in the history; a run of them reads as one line. Its entry keeps the
    /// latest line's identity, so copying shows the stored text; a line in `kept`, which a search
    /// landed on, stands alone.
    static func foldingWatchdogRuns(_ messages: [Self], keeping kept: Set<UUID> = []) -> [Self] {
        var shown: [Self] = []
        var run: [Self] = []
        func flush() {
            guard let last = run.last else { return }
            shown.append(run.count == 1 ? last : .init(
                id: last.id, role: last.role,
                text: String(localized: "\(run.count) Zustellhinweise, zuletzt: \(last.text)", bundle: .main),
                createdAt: last.createdAt, isEvent: true,
            ))
            run = []
        }
        for message in messages {
            if message.isDeliveryWatchdogLine, !kept.contains(message.id) {
                run.append(message)
            } else {
                flush()
                shown.append(message)
            }
        }
        flush()
        return shown
    }

    /// Cockpit notes belong in the timeline, including ones written before they were marked:
    /// hand-over requests of sessions, parallel-work hints and nudges of stalled sessions.
    var isTimelineEvent: Bool {
        if isCockpitEvent {
            return true
        }
        if role == .user, text.hasPrefix("@"), text.contains(" möchte abgeben (") {
            return true
        }
        return role == .coordinator
            && (text.hasPrefix("Parallelarbeit in ") || text.contains(" stand mit offenem Ziel still"))
    }
}
