import AutomationDomain
import CompanionAPI
import Foundation

extension CockpitRootView {
    /// Quiet metadata preserves source waiting state without creating an alert-zone record.
    func companionInboxEvents(now _: Date) -> [CompanionInboxEvent] {
        guard let automation else { return [] }
        let sessions = Dictionary(workspaceSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var activeFingerprints: [String: String] = [:]
        for question in questionCenter.desk {
            guard let session = sessions[question.sessionID], !scopeStopped(session),
                  let occurrence = inboxQuestionOccurrence(question) else { continue }
            activeFingerprints[CockpitInboxProjection.questionEventID(occurrence)] =
                CompanionQuestion.stableID(for: question.id)
        }
        let deskReady = didBootstrapWorkspace && questionCenter.closures.didRestore
        return Self.filterCompanionInboxItems(
            automation.inboxProjection.mirroredItems, activeFingerprints: activeFingerprints, deskReady: deskReady,
        ).map { item in
            Self.companionInboxEvent(
                item, session: item.event.source.sessionID.flatMap { sessions[$0] },
                fingerprint: activeFingerprints[item.id],
            )
        }
    }

    /// Excludes expired delivery failures and dead non-answerable waiting questions from the iOS mirror
    /// so the phone never displays contradictory open items while waiting for the next hygiene tick (TC#320).
    static func filterCompanionInboxItems(
        _ items: [InboxItem], activeFingerprints: [String: String], deskReady: Bool,
    ) -> [InboxItem] {
        items.filter { item in
            let event = item.event
            if item.disposition.visibility == .normal, event.isExpiredDeliveryFailure {
                return false
            }
            if deskReady, item.disposition.visibility == .normal,
               event.kind == .question, event.status == .waiting,
               activeFingerprints[item.id] == nil {
                return false
            }
            return true
        }
    }

    /// Presentation only: original event/revisions remain the authority for the existing Mac CAS bridge.
    static func companionInboxEvent(
        _ item: InboxItem, session: WorkspaceSession?, fingerprint: String?,
    ) -> CompanionInboxEvent {
        let event = item.event
        let disposition = item.disposition
        return CompanionInboxEvent(
            eventID: event.id, eventRevision: event.revision, dispositionRevision: disposition.revision,
            eventKind: event.kind.rawValue, status: event.status.rawValue,
            title: companionInboxStoredTitle(event), sourceLabel: companionInboxSourceLabel(event, session: session),
            visibility: disposition.visibility.rawValue,
            readAt: disposition.readAt, snoozedUntil: disposition.snoozedUntil,
            createdAt: event.createdAt, updatedAt: max(event.updatedAt, disposition.updatedAt),
            sessionID: event.source.sessionID?.rawValue, scheduleID: event.source.scheduleID,
            // Existing exact occurrence binding; the phone joins its already-authorized current question.
            questionFingerprint: fingerprint,
        )
    }

    private static func companionInboxStoredTitle(_ event: InboxEvent) -> String {
        if event.id.hasPrefix("instruction|"), event.title == "Nutzeranweisung" {
            return "companion.inbox.instruction"
        }
        if event.kind == .question, event.title == "Rückfrage · " + event.source.label {
            return "companion.inbox.question"
        }
        // Concrete titles are metadata. Never promote a mail, question or instruction body into the state zone.
        return event.title
    }

    private static func companionInboxSourceLabel(_ event: InboxEvent, session: WorkspaceSession?) -> String {
        guard let session, event.source.sessionID == session.id,
              event.source.projectID == session.projectID,
              let account = event.source.accountID, account == session.accountID,
              let thread = event.source.threadID, !thread.isEmpty, thread == session.threadID else {
            return event.source.label
        }
        // Current labels describe only the same original project/account/thread, never a rebound tile.
        let labels = [session.project, session.session, event.source.label].reduce(into: [String]()) { result, value in
            let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty, !result.contains(label) {
                result.append(label)
            }
        }
        return labels.joined(separator: " · ")
    }
}
