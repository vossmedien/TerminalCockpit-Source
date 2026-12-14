import CompanionAPI
import Foundation

/// Only Mac-observed links enter this bounded, transient allowlist. A restart invalidates old references.
///
/// Every companion tick publishes once per session. Filtering the whole allowlist on each call made the
/// tick quadratic in sessions × grants (sample of build 1604: `publish` ~650 of 3,544 main-thread
/// samples), so grants are indexed by session, their well-formedness is checked once when stored and
/// the global sweep of other sessions' expired or revoked grants runs at most every `pruneInterval`.
/// A lingering grant stays unusable: `require` checks lifetime and authorization itself, and the sweep
/// runs before the capacity limit could refuse a new grant.
@MainActor
enum CockpitCompanionFileReferences {
    private struct Grant {
        let reference: CompanionFileReference
        let isWellFormed: Bool
        let authorize: @Sendable () throws -> Void

        func isCurrent(now: Date) -> Bool {
            isWellFormed && reference.isWithinLifetime(now: now) && (try? authorize()) != nil
        }
    }

    static let capacity = 4096
    static let pruneInterval: TimeInterval = 60

    private static var references: [UUID: Grant] = [:]
    private static var bySession: [UUID: Set<UUID>] = [:]

    /// The session still has links on the allowlist that a new publication would have to retract.
    static func hasPublished(sessionID: UUID) -> Bool {
        bySession[sessionID]?.isEmpty == false
    }

    private static var nextPrune = Date.distantPast
    /// Sessions whose last result lost links to the capacity limit; a retry may get them in.
    private static var truncated: Set<UUID> = []
    /// Local links per message text; a tick parses only new or changed messages.
    private static var linksByText: [String: [URL]] = [:]

    static func publish(
        source: CompanionFileSource, messages: [(id: String, text: String)], now: Date = Date(),
        authorize: @escaping @Sendable () throws -> Void = {},
    ) -> [CompanionFileReference] {
        if now >= nextPrune {
            prune(now: now)
        }
        let own = (bySession[source.sessionID] ?? []).compactMap { references[$0] }
        let existing = own.filter { $0.reference.source == source && $0.isCurrent(now: now) }
        let published = select(source: source, messages: messages, existing: existing, now: now)
        let retained = Set(published.map(\.reference.id))
        for id in bySession[source.sessionID] ?? [] where !retained.contains(id) {
            references[id] = nil
        }
        bySession[source.sessionID] = nil
        if references.count + published.count >= capacity {
            prune(now: now)
        }
        // Bounded to protect snapshot/host memory; excess links remain unavailable until older grants expire.
        for grant in published where references.count < capacity || references[grant.reference.id] != nil {
            references[grant.reference.id] = Grant(
                reference: grant.reference, isWellFormed: grant.isWellFormed, authorize: authorize,
            )
            bySession[source.sessionID, default: []].insert(grant.reference.id)
        }
        let result = published.map(\.reference).filter { references[$0.id]?.reference == $0 }
        if result.count < published.count {
            truncated.insert(source.sessionID)
        } else {
            truncated.remove(source.sessionID)
        }
        return result
    }

    /// The same references, still stored as published for this session and fresh enough that
    /// `publish` would hand them out unchanged; a caller may then reuse its previous result. A due sweep
    /// answers no, so the sweep still runs while every session reuses its result.
    static func isStillPublished(_ published: [CompanionFileReference], sessionID: UUID, now: Date = Date()) -> Bool {
        guard now < nextPrune, !truncated.contains(sessionID),
              bySession[sessionID] ?? [] == Set(published.map(\.id)) else { return false }
        return published.allSatisfy { reference in
            guard let grant = references[reference.id], grant.reference == reference else { return false }
            return reference.expiresAt > now.addingTimeInterval(60) && grant.isCurrent(now: now)
        }
    }

    static func require(_ reference: CompanionFileReference, now: Date = Date()) throws {
        guard reference.isCurrent(now: now), let grant = references[reference.id], grant.reference == reference else {
            throw CompanionFileFailure.unavailable
        }
        try grant.authorize()
    }

    /// Drops expired and revoked grants of every session.
    static func prune(now: Date = Date()) {
        nextPrune = now.addingTimeInterval(pruneInterval)
        references = references.filter { $0.value.isCurrent(now: now) }
        bySession = bySession.compactMapValues { ids in
            let kept = ids.filter { references[$0] != nil }
            return kept.isEmpty ? nil : kept
        }
    }

    private static func select(
        source: CompanionFileSource, messages: [(id: String, text: String)], existing: [Grant], now: Date,
    ) -> [Grant] {
        var published: [Grant] = []
        for message in messages {
            for link in links(in: message.text) {
                // The mirrored window is bounded; more than 16 links needs paging, not an unbounded snapshot.
                guard published.count < 16 else { break }
                let grant = existing.first {
                    $0.reference.messageID == message.id && $0.reference.link == link.absoluteString
                        && $0.reference.expiresAt > now.addingTimeInterval(60)
                } ?? fresh(source: source, messageID: message.id, link: link.absoluteString, now: now)
                guard grant.isWellFormed, grant.reference.isWithinLifetime(now: now) else { continue }
                published.append(grant)
            }
        }
        return published
    }

    private static func fresh(source: CompanionFileSource, messageID: String, link: String, now: Date) -> Grant {
        let reference = CompanionFileReference(
            source: source, messageID: messageID, link: link,
            expiresAt: now.addingTimeInterval(CompanionFileReference.lifetime),
        )
        return Grant(reference: reference, isWellFormed: reference.isWellFormed, authorize: {})
    }

    private static func links(in text: String) -> [URL] {
        if let cached = linksByText[text] {
            return cached
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let links = (try? AttributedString(markdown: text, options: options)).map { markdown in
            Set(markdown.runs.compactMap(\.link).filter(CompanionFileLink.isLocal))
                .sorted { $0.absoluteString < $1.absoluteString }
        } ?? []
        // Ceiling: texts of the retained message windows; clearing at this size bounds unusual churn.
        if linksByText.count > 2048 {
            linksByText.removeAll()
        }
        linksByText[text] = links
        return links
    }
}
