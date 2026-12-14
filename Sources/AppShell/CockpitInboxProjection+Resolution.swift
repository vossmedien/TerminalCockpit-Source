import AutomationDomain
import CoreDomain
import Foundation
import InboxFeature

extension CockpitInboxProjection {
    func resolveNativeQuestions(_ resolutions: [CockpitInboxQuestionResolution]) async throws {
        for source in resolutions {
            let page = try await persistence.inboxPage(.init(
                filter: .all, sessionID: source.sessionID, kind: .question,
                questionID: source.occurrenceID, limit: 200,
            ))
            for item in page.items where item.event.status == .waiting {
                guard item.event.source.accountID == source.accountID,
                      item.event.source.threadID == source.threadID,
                      // A restarted reader first sees the same native dialog after its persisted issue
                      // time. A newer reappearance, after this closure's first read, stays protected.
                      source.issuedAt.map({ item.event.createdAt <= $0 + 0.001 }) ?? true,
                      item.event.revision < Int.max else { continue }
                var event = item.event
                event.status = source.isAnswered ? .resolved : .superseded
                if !source.isAnswered {
                    event.body += "\n" + String(
                        localized: "Verfallen: Der ursprüngliche Dialog ist nicht mehr offen.", bundle: .main,
                    )
                }
                event.updatedAt = Date()
                event.revision += 1
                try await persistence.upsertInboxEvent(event, expectedRevision: item.event.revision)
            }
        }
    }
}

extension CockpitQuestionCenter {
    /// Screen readers may omit a timestamp. Retain one first observation through flickering reads;
    /// only a confirmed closure allows the same native occurrence to acquire a new issue time.
    func inboxDatedQuestions(_ values: [CockpitQuestion], now: Date) -> [CockpitQuestion] {
        values.map { value in
            guard value.askedAt == nil, value.occurrenceID?.isEmpty == false,
                  value.dialog != nil || value.source.family == "terminal" else { return value }
            var dated = value
            let previous = question(id: value.id) ?? closingQuestion(id: value.id)
            dated.askedAt = previous?.occurrenceID == value.occurrenceID ? previous?.askedAt ?? now : now
            return dated
        }
    }
}

extension CockpitRootView {
    var resolvedInboxQuestionOccurrences: [CockpitInboxQuestionResolution] {
        let native = workspaceSessions.flatMap { session in
            guard let threadID = session.threadID else { return [CockpitInboxQuestionResolution]() }
            let runtime = runtimeStore.runtime(for: session.id)
            let observed = CockpitNativeQuestions.entry(for: session, runtime: runtime)?.snapshot
            let live = CockpitNativeQuestions.liveEntry(for: session, runtime: runtime)?.snapshot
            let resolved = ((observed?.resolvedOccurrenceIDs ?? []) + (live?.resolvedLiveAsyncOccurrenceIDs ?? []))
                .map {
                    CockpitInboxQuestionResolution(
                        sessionID: session.id, accountID: session.accountID, threadID: threadID, occurrenceID: $0,
                        isLiveAsync: live?.resolvedLiveAsyncOccurrenceIDs.contains($0) == true,
                    )
                }
            return resolved + (live?.closedLiveAsyncOccurrenceIDs ?? []).map {
                CockpitInboxQuestionResolution(
                    sessionID: session.id, accountID: session.accountID, threadID: threadID, occurrenceID: $0,
                    isLiveAsync: true, isAnswered: false,
                )
            }
        }
        let supervised = orchestration?.liveSnapshots.values.flatMap { snapshot in
            guard let session = workspaceSessions.first(where: { $0.id == snapshot.identity.sessionID }),
                  session.accountID == snapshot.identity.accountID,
                  session.threadID == snapshot.identity.threadID,
                  let threadID = session.threadID else { return [CockpitInboxQuestionResolution]() }
            return snapshot.resolvedQuestionOccurrenceIDs.map {
                .init(sessionID: session.id, accountID: session.accountID, threadID: threadID, occurrenceID: $0)
            }
        } ?? []
        let offset = questionCenter.inboxResolutionOffset
        questionCenter.inboxResolutionOffset = offset < Int.max - CockpitInboxProjectionSnapshot.maximumReceipts
            ? offset + CockpitInboxProjectionSnapshot.maximumReceipts / 2 : 0
        return Self.currentInboxResolutions(
            native: native, supervised: supervised, closed: closedInboxDialogOccurrences,
            offset: offset,
        )
    }

    /// Share the existing bound across screen and native evidence. Rotate each retained source so
    /// even a full, unchanged source cannot starve the other's receipts or its own later entries.
    static func currentInboxResolutions(
        native: [CockpitInboxQuestionResolution], supervised: [CockpitInboxQuestionResolution],
        closed: [CockpitInboxQuestionResolution], offset: Int = 0,
    ) -> [CockpitInboxQuestionResolution] {
        let closed = deduplicatedInboxResolutions(closed)
        let native = deduplicatedInboxResolutions(native + supervised)
        var result: [CockpitInboxQuestionResolution] = []
        for index in 0 ..< max(closed.count, native.count) {
            for source in [closed, native] where index < source.count {
                result.append(source[(offset % source.count + index) % source.count])
                if result.count == CockpitInboxProjectionSnapshot.maximumReceipts {
                    return result
                }
            }
        }
        return result
    }

    private static func deduplicatedInboxResolutions(
        _ values: [CockpitInboxQuestionResolution],
    ) -> [CockpitInboxQuestionResolution] {
        var seen = Set<String>()
        return values.filter { value in
            seen.insert(inboxResolutionKey(value)).inserted
        }
    }

    private static func inboxResolutionKey(_ value: CockpitInboxQuestionResolution) -> String {
        [
            value.sessionID.rawValue.uuidString, value.accountID.rawValue.uuidString, value.threadID,
            value.occurrenceID, value.issuedAt.map { String($0.timeIntervalSince1970) } ?? "",
            String(value.isLiveAsync), String(value.isAnswered),
        ].map { "\($0.utf8.count):\($0)" }.joined()
    }

    private var closedInboxDialogOccurrences: [CockpitInboxQuestionResolution] {
        questionCenter.closedDialogOccurrences.compactMap { question in
            guard let issuedAt = question.askedAt, let source = inboxQuestionOccurrence(question),
                  let account = source.accountID, let thread = source.threadID else { return nil }
            return .init(
                sessionID: source.sessionID, accountID: account, threadID: thread,
                occurrenceID: source.questionID ?? source.occurrenceID, isAnswered: false, issuedAt: issuedAt,
            )
        }
    }
}

extension CockpitInboxProjection {
    func expireInactiveNotifications(now: Date) async throws {
        guard lastExpiryAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        try await persistence.expireInactiveDecisions(now: now)
        lastExpiryAt = now
    }

    func upsertIfChanged(_ candidate: InboxEvent) async throws {
        guard let existing = try await persistence.inboxItem(id: candidate.id) else {
            try await persistence.upsertInboxEvent(candidate, expectedRevision: nil); return
        }
        // A source unchanged for 48h cannot reopen its expired notification on every tick.
        if existing.event.status == .superseded, candidate.updatedAt < existing.event.updatedAt,
           InboxExpiry.expired(candidate, at: existing.event.updatedAt) != nil {
            return
        }
        // A finished exact native event remains finished, including across app/client restarts.
        // New real questions have a new thread/turn/call/index event ID, even with identical words.
        // A question hygiene closed and archived (goal end, newer question) is not reopened by the
        // still-visible dialog either; otherwise both would rewrite it every pass.
        if candidate.kind == .question, [.resolved, .superseded].contains(existing.event.status),
           candidate.source.questionID?.hasPrefix("codex-async-question|") == true
           || existing.disposition.visibility == .archived || candidate.createdAt < existing.event.updatedAt {
            return
        }
        var event = candidate
        guard changed(event, from: existing.event)
            || (InboxExpiry.tracksInactivity(event) && event.updatedAt > existing.event.updatedAt) else { return }
        let renewedQuestion = event.kind == .question && event.createdAt > existing.event.updatedAt
        event = InboxEvent(
            id: event.id, kind: event.kind, status: event.status, title: event.title, body: event.body,
            source: event.source, createdAt: renewedQuestion ? event.createdAt : existing.event.createdAt,
            updatedAt: event.updatedAt,
            revision: existing.event.revision + 1,
        )
        try await persistence.upsertInboxEvent(event, expectedRevision: existing.event.revision)
    }

    private func changed(_ next: InboxEvent, from old: InboxEvent) -> Bool {
        next.kind != old.kind || next.status != old.status || next.title != old.title
            || next.body != old.body || next.source != old.source
    }
}
