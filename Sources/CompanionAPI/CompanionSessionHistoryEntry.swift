import Foundation

/// A projection of already mirrored replies and user-requested reports, never a new model call.
public struct CompanionSessionHistoryEntry: Equatable, Identifiable, Sendable {
    public enum Kind: Sendable { case reply, report }

    public let id: String
    public let sessionID: UUID
    public let project: String
    public let session: String
    public let provider: String
    public let account: String?
    public let date: Date
    public let isObservedTime: Bool
    public let kind: Kind
    public let text: String
    public var fileLinks: [CompanionFileReference] = []

    /// The same bounded recent window on Mac and phone; session details retain the source context.
    public static func recent(_ sessions: [CompanionSessionSnapshot]) -> [Self] {
        window(entries(in: sessions))
    }

    /// The display window over entries already taken from their sessions: newest first, at most 100.
    public static func window(_ entries: [Self]) -> [Self] {
        entries.sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }.prefix(100).map(\.self)
    }

    /// Already retained messages, for filtering the selected context before applying a display window.
    public static func entries(in sessions: [CompanionSessionSnapshot]) -> [Self] {
        sessions.flatMap(entries)
    }

    private static func entries(_ session: CompanionSessionSnapshot) -> [Self] {
        let source = [
            session.sessionID.uuidString,
            session.sourceAccountID?.uuidString ?? "",
            session.sourceThreadID ?? "",
        ].joined(separator: "|")
        // A message's link key is a hash; only a session that publishes links needs it.
        let hasLinks = session.fileLinks?.isEmpty == false
        var entries = session.messages.map {
            Self(
                id: source + "|reply:" + $0.stableKey,
                sessionID: session.sessionID,
                project: session.project,
                session: session.title,
                provider: session.provider,
                account: session.account,
                date: $0.at,
                isObservedTime: $0.isObservedTime == true,
                kind: .reply,
                text: $0.text,
                fileLinks: hasLinks
                    ? session.fileLinks(forMessageID: "reply:" + CompanionFileReference.messageKey($0.stableKey)) : [],
            )
        }
        if let report = session.summary, report.status == .completed,
           report.sourceAccountID == session.sourceAccountID,
           report.sourceThreadID == session.sourceThreadID, let text = report.text, !text.isEmpty {
            entries.append(Self(
                id: source + "|report:" + report.requestID.uuidString, sessionID: session.sessionID,
                project: session.project, session: session.title, provider: report.provider,
                account: report.account, date: report.createdAt ?? report.capturedAt,
                isObservedTime: report.createdAt == nil, kind: .report, text: text,
                fileLinks: session.fileLinks(forMessageID: "report:" + report.requestID.uuidString),
            ))
        }
        return entries
    }
}
