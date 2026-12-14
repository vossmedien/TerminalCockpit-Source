import CockpitInboxFeature
import CompanionAPI
import Foundation
import ReleaseChannelFeature

/// The file links of one session's mirrored messages, published again only when their inputs changed.
/// The companion tick rebuilt every session's links, with a SHA-256 per message and a Markdown parse
/// per text, although most sessions had not changed since the previous tick (sample of build 1604:
/// `addingCompanionFileLinks` ~2,000 of 3,544 main-thread samples). A previous result is reused only
/// while the allowlist still holds exactly those references, fresh and authorized, so the published
/// links equal what a new publication would produce.
@MainActor
enum CockpitCompanionFileLinkMemo {
    struct Report: Equatable {
        let id: String
        let text: String
    }

    private struct Entry {
        let source: CompanionFileSource
        let messages: [CompanionSessionSnapshot.Message]
        let report: Report?
        let references: [CompanionFileReference]
    }

    private static var entries: [UUID: Entry] = [:]
    private static var messageKeys: [String: String] = [:]

    static func references(
        source: CompanionFileSource, messages: [CompanionSessionSnapshot.Message], report: Report?,
        now: Date = Date(), publish: ([(id: String, text: String)]) -> [CompanionFileReference],
    ) -> [CompanionFileReference] {
        if let entry = entries[source.sessionID], entry.source == source, entry.report == report,
           entry.messages == messages,
           CockpitCompanionFileReferences.isStillPublished(entry.references, sessionID: source.sessionID, now: now) {
            return entry.references
        }
        var inputs = messages.map { (id: "reply:" + messageKey($0.stableKey), text: $0.text) }
        if let report {
            inputs.append((report.id, report.text))
        }
        let references = publish(inputs)
        // Ceiling: one entry per mirrored session; clearing at this size bounds closed-session churn.
        if entries.count > 1024 {
            entries.removeAll()
        }
        entries[source.sessionID] = Entry(source: source, messages: messages, report: report, references: references)
        return references
    }

    /// `CompanionFileReference.messageKey`, hashed once per message instead of on every tick.
    static func messageKey(_ stableKey: String) -> String {
        if let key = messageKeys[stableKey] {
            return key
        }
        let key = CompanionFileReference.messageKey(stableKey)
        if messageKeys.count > 4096 {
            messageKeys.removeAll()
        }
        messageKeys[stableKey] = key
        return key
    }
}
