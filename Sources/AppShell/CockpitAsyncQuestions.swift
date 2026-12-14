import AutomationDomain
import CodexAPI
import CoreDomain
import Foundation
import InboxFeature

enum CockpitAsyncQuestionProjection {
    static func question(
        _ occurrence: CodexAsyncQuestionOccurrence, sessionID: SessionID, project: String,
        observedLive: Bool = false, requiresSessionOpen: Bool = false,
    ) -> CockpitQuestion {
        var question = CockpitQuestion(
            sessionID: sessionID, project: project, question: occurrence.title,
            route: requiresSessionOpen ? .openOnly : .codexAsync(itemID: occurrence.questionItemID),
        )
        question.occurrenceID = occurrence.occurrenceID
        question.origin = .codexInput
        question.nativeOptions = occurrence.options
        question.askedAt = occurrence.issuedAt ?? (observedLive ? occurrence.capturedAt : nil)
        question.dialogOccurrenceKey = occurrence.sourceKey
        return question
    }
}

/// A review source is not an actionable question, and must never enter the question center or
/// the companion's question list. The existing Inbox consumes it as historical information.
struct CockpitAsyncQuestionReview: Equatable {
    let sessionID: SessionID
    let projectID: ProjectID
    let accountID: AccountID
    let historyAccountID: AccountID
    let occurrence: CodexAsyncQuestionOccurrence
    let state: CodexAsyncQuestionObservationPolicy.ReviewState
}

/// Pure historical presentation. None of these records belongs to the actionable question center.
enum CockpitInboxAsyncReviewProjection {
    static func event(_ review: CockpitAsyncQuestionReview, existing: InboxItem? = nil) -> InboxEvent? {
        var binding = CockpitInboxAsyncReviewBinding(review)
        binding.exactNativeReplyReferenceObserved = review.state == .exactReplyReferenceObserved
        if let existing {
            guard CockpitInboxAsyncReviewBinding.read(existing.event)?.eventID == binding.eventID else { return nil }
            // First observed content/time and existing closure evidence remain immutable.
            return existing.event
        }
        guard let key = binding.sourceKey,
              review.occurrence.capturedAt.timeIntervalSince1970.isFinite else { return nil }
        let issued = review.occurrence.issuedAt
        let timeDetail = issued
            .map { String(localized: "Ursprüngliche Callzeit: ", bundle: .main) + $0.formatted(.iso8601) }
            ?? String(
                localized: "Ursprüngliche Callzeit unbekannt. Das Datum dieser Information ist die erste Beobachtung.",
                bundle: .main,
            )
        let excerpt = String(review.occurrence.title.prefix(1200))
        let options = review.occurrence.options.joined(separator: " · ")
        let optionsDetail = options.isEmpty ? "" : String(
            localized: "\nHistorische Optionen (keine Antwortfreigabe): ",
            bundle: .main,
        )
            + String(options.prefix(1200))
        let coverage = review.occurrence.title.count > 1200 || options.count > 1200
            ? String(localized: "\nHistorischer Auszug; Inhalt gekürzt.", bundle: .main) : ""
        return InboxEvent(
            id: binding.eventID, kind: .summary, status: .informational,
            title: title(exactReplyReferenceObserved: binding.exactNativeReplyReferenceObserved),
            body: String(
                localized: "Keine bestätigte aktuelle Nativefrage; keine Antwort- oder Steuerfreigabe.\n",
                bundle: .main,
            )
                + timeDetail + "\n\n" + excerpt + optionsDetail + coverage,
            source: .init(
                label: String(localized: "Codex · Historie", bundle: .main), projectID: binding.projectID,
                sessionID: binding.sessionID,
                accountID: binding.accountID, threadID: binding.threadID,
                questionID: binding.occurrenceID, dialogKey: key,
            ), createdAt: issued ?? review.occurrence.capturedAt,
        )
    }

    static func retainingInformation(
        _ item: InboxItem, operationalIDs: Set<String>, resolutions: [CockpitInboxQuestionResolution],
    ) -> InboxEvent {
        var event = item.event
        guard event.status != .resolved, event.status != .superseded else { return event }
        if var binding = CockpitInboxAsyncReviewBinding.read(event) {
            guard !binding.exactNativeReplyReferenceObserved, resolutions.contains(where: binding.matches),
                  event.status == .informational else { return event }
            binding.exactNativeReplyReferenceObserved = true
            guard let key = binding.sourceKey else { return event }
            event.source.dialogKey = key
            event.title = title(exactReplyReferenceObserved: true)
            // This is negative live-readiness evidence, not confirmed native acceptance.
            return event
        }
        guard event.kind == .question, event.status == .waiting,
              event.source.questionID?.hasPrefix("codex-async-question|") == true,
              !operationalIDs.contains(event.id) else { return event }
        // Legacy has no history binding. Preserve its full source/body/times and disposition;
        // do not associate it with a newer profile or claim it was answered.
        event.kind = .summary
        event.status = .informational
        event.title = String(localized: "Historische Rückfrage · Livebindung unbestätigt", bundle: .main)
        return event
    }

    private static func title(exactReplyReferenceObserved: Bool) -> String {
        exactReplyReferenceObserved
            ? String(localized: "Historische Rückfrage · Exakte Antwortreferenz beobachtet", bundle: .main)
            : String(localized: "Historische Rückfrage · Unbestätigte Information", bundle: .main)
    }
}

extension CockpitInboxProjection {
    func retainAsyncReviews(
        _ reviews: [CockpitAsyncQuestionReview], isCurrent: @MainActor () -> Bool,
    ) async throws {
        for review in reviews {
            guard isCurrent(), !Task.isCancelled else { return }
            guard let candidate = CockpitInboxAsyncReviewProjection.event(review) else { continue }
            let old = try await persistence.inboxItem(id: candidate.id)
            guard isCurrent(), !Task.isCancelled else { return }
            // Re-reading a rollout never recaptures an event's time, content or user disposition.
            guard old == nil else { continue }
            try await persistence.upsertInboxEvent(candidate, expectedRevision: nil)
        }
    }

    func retainAsyncInformation(
        _ items: [InboxItem], snapshot: CockpitInboxProjectionSnapshot, isCurrent: @MainActor () -> Bool,
    ) async throws -> [InboxItem] {
        let operational = Set(snapshot.questions.map(Self.questionEventID))
        var retained: [InboxItem] = []
        for item in items {
            guard isCurrent(), !Task.isCancelled else { return retained }
            var event = CockpitInboxAsyncReviewProjection.retainingInformation(
                item, operationalIDs: operational, resolutions: snapshot.resolvedQuestions,
            )
            if event != item.event, event.revision < Int.max {
                event.revision += 1
                try await persistence.upsertInboxEvent(event, expectedRevision: item.event.revision)
            } else {
                event = item.event
            }
            retained.append(InboxItem(event: event, disposition: item.disposition))
        }
        return retained
    }
}

extension CockpitRootView {
    /// Only exact events on this session's currently bound native connection are actionable.
    func nativeAsyncQuestions(now: Date) -> [CockpitQuestion] {
        workspaceSessions.flatMap { session in
            guard let entry = CockpitNativeQuestions.liveEntry(
                for: session, runtime: runtimeStore.runtime(for: session.id), now: now,
            ) else { return [CockpitQuestion]() }
            return entry.snapshot.liveAsyncQuestions.compactMap { occurrence in
                guard entry.snapshot.liveAsyncConnectionID != nil,
                      !entry.snapshot.resolvedLiveAsyncOccurrenceIDs.contains(occurrence.occurrenceID),
                      !entry.snapshot.closedLiveAsyncOccurrenceIDs.contains(occurrence.occurrenceID) else { return nil }
                return CockpitAsyncQuestionProjection.question(
                    occurrence, sessionID: session.id, project: session.project, observedLive: true,
                    requiresSessionOpen: entry.snapshot.liveAsyncServerRequestOccurrenceIDs
                        .contains(occurrence.occurrenceID),
                )
            }
        }
    }

    /// Bounded existing observations only; no new native call, timer or persistence write.
    func nativeAsyncQuestionsForReview(now: Date) -> [CockpitAsyncQuestionReview] {
        workspaceSessions.flatMap { session in
            guard let entry = CockpitNativeQuestions.entry(
                for: session, runtime: runtimeStore.runtime(for: session.id), now: now,
            ) else { return [CockpitAsyncQuestionReview]() }
            return entry.snapshot.observedAsyncQuestions.compactMap { occurrence in
                guard !entry.snapshot.liveAsyncQuestions
                    .contains(where: { $0.occurrenceID == occurrence.occurrenceID }),
                    !entry.snapshot.closedLiveAsyncOccurrenceIDs.contains(occurrence.occurrenceID) else { return nil }
                guard let state = CodexAsyncQuestionObservationPolicy.reviewState(
                    for: occurrence, snapshot: entry.snapshot, now: now,
                    maximumAge: CockpitNativeQuestions.freshness,
                ) else { return nil }
                return CockpitAsyncQuestionReview(
                    sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
                    historyAccountID: session.effectiveHistoryAccountID, occurrence: occurrence, state: state,
                )
            }
        }
    }
}
