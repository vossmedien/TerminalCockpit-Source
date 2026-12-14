import AutomationDomain
import CoreDomain
import CryptoKit
import Foundation

struct CompletionAnnouncement {
    let marker: String
    let event: InboxEvent
    var postsNotice: Bool
}

/// A completion may close its tile only after this window has shown it and its durable Inbox
/// receipt made the notification eligible. Markers bind both receipts to one completion, so a
/// later turn cannot inherit the earlier completion's presentation.
@MainActor
final class CompletionPresentationGate {
    private var focusedMarkers: [SessionID: (marker: String, at: Date)] = [:]
    private var notifiedMarkers: [SessionID: String] = [:]

    func recordFocus(sessionID: SessionID, marker: String, focused: Bool, now: Date = Date()) {
        guard focused, focusedMarkers[sessionID]?.marker != marker else { return }
        focusedMarkers[sessionID] = (marker, now)
    }

    /// Background events may only observe the current terminal. They must never focus it.
    func recordExistingFocus(sessionID: SessionID, marker: String, focusedSessionID: SessionID?) {
        recordFocus(sessionID: sessionID, marker: marker, focused: focusedSessionID == sessionID)
    }

    func recordNotification(sessionID: SessionID, marker: String) {
        notifiedMarkers[sessionID] = marker
    }

    /// When this window first showed this completion in focus, if it did.
    func focusedAt(sessionID: SessionID, marker: String) -> Date? {
        focusedMarkers[sessionID].flatMap { $0.marker == marker ? $0.at : nil }
    }

    func focusDelayElapsed(sessionID: SessionID, marker: String, delay: TimeInterval, now: Date) -> Bool {
        guard delay.isFinite, delay >= 0, let focused = focusedMarkers[sessionID],
              focused.marker == marker else { return false }
        return now.timeIntervalSince(focused.at) >= delay
    }

    func permitsClosure(sessionID: SessionID, marker: String, delay: TimeInterval = 0, now: Date = Date()) -> Bool {
        notifiedMarkers[sessionID] == marker
            && focusDelayElapsed(sessionID: sessionID, marker: marker, delay: delay, now: now)
    }

    func retain(_ sessions: Set<SessionID>) {
        focusedMarkers = focusedMarkers.filter { sessions.contains($0.key) }
        notifiedMarkers = notifiedMarkers.filter { sessions.contains($0.key) }
    }

    func invalidateFocus(sessionID: SessionID, after lastInput: Date?) {
        guard let lastInput, let focused = focusedMarkers[sessionID], lastInput > focused.at else { return }
        focusedMarkers[sessionID] = nil
    }
}

extension CockpitRootView {
    func observeNativeGoalCompletion(
        _ session: WorkspaceSession, objective: String?, createdAt: Int64?, status: String?,
    ) {
        let marker = session.threadID.flatMap { thread in
            createdAt.map { "native|\(session.id.rawValue)|\(thread)|\($0)" }
        }
        if appearsActive, status == "complete", let marker, CockpitWorkerLinks.shared.links[session.id] == nil,
           sessionStatus(for: session) == .done, !waitsForUser(session.id) {
            CockpitFinishedWork.presentation.recordExistingFocus(
                sessionID: session.id, marker: marker,
                focusedSessionID: focusedSessionID.map(SessionID.init(rawValue:)),
            )
        }
        guard CockpitFinishedWork.nativeTracker.observe(sessionID: session.id, marker: marker, status: status),
              let marker else { return }
        announceCompletion(session, marker: marker, objective: objective)
    }

    func noteNativeGoalCompletions() {
        let sessions = Set(workspaceSessions.map(\.id))
        CockpitFinishedWork.nativeTracker.retain(sessions)
        CockpitFinishedWork.presentation.retain(sessions)
        for snapshot in (orchestration?.liveSnapshots ?? [:]).values {
            guard let session = workspaceSessions.first(where: {
                $0.id == snapshot.identity.sessionID && $0.accountID == snapshot.identity.accountID
                    && $0.threadID == snapshot.identity.threadID
            }), snapshot.nativeGoalCreatedAt != nil else { continue }
            CockpitFinishedWork.presentation.invalidateFocus(
                sessionID: session.id, after: sessionInputAt(session.id),
            )
            observeNativeGoalCompletion(
                session, objective: snapshot.goal, createdAt: snapshot.nativeGoalCreatedAt, status: snapshot.goalStatus,
            )
        }
    }

    func announceCompletion(
        _ session: WorkspaceSession, marker: String, objective: String?,
        title: String = String(localized: "Ziel erreicht", bundle: .main), postsNotice: Bool = true,
    ) {
        let now = Date()
        let body = "\(session.project) · \(session.session)\n" + String((objective ?? "").prefix(500))
        let digest = SHA256.hash(data: Data(marker.utf8)).map { String(format: "%02x", $0) }.joined()
        let event = InboxEvent(
            id: "completion|" + digest,
            kind: .result, status: .resolved, title: title, body: body,
            source: .init(
                label: session.session,
                projectID: session.projectID,
                sessionID: session.id,
                accountID: session.accountID,
                threadID: session.threadID,
            ), createdAt: now,
        )
        guard !CockpitFinishedWork.completions.contains(where: { $0.id == event.id }) else { return }
        let known = CockpitFinishedWork.completions + (automation?.inboxProjection.mirroredItems.map(\.event) ?? [])
        guard !CockpitCompletionDedupe.repeats(event, among: known) else {
            // The report's entry stays; a goal's notice that it would have posted is kept.
            if postsNotice, let index = CockpitFinishedWork.pendingAnnouncements
                .firstIndex(where: { $0.event.source.sessionID == session.id }) {
                CockpitFinishedWork.pendingAnnouncements[index].postsNotice = true
            }
            return
        }
        // A completed background Goal is an inbox event, not an instruction to open its
        // terminal. Moving focus here made a background worker look as if the user had
        // explicitly opened it. Only record presentation when this exact terminal was
        // already visible in the current window.
        if appearsActive, CockpitWorkerLinks.shared.links[session.id] == nil {
            CockpitFinishedWork.presentation.recordExistingFocus(
                sessionID: session.id, marker: marker,
                focusedSessionID: focusedSessionID.map(SessionID.init(rawValue:)),
            )
        }
        CockpitFinishedWork.completions.append(event)
        CockpitFinishedWork.completions = Array(CockpitFinishedWork.completions.suffix(200))
        CockpitFinishedWork.pendingAnnouncements.append(.init(marker: marker, event: event, postsNotice: postsNotice))
        CockpitFinishedWork.pendingAnnouncements = Array(CockpitFinishedWork.pendingAnnouncements.suffix(200))
    }

    /// The existing Inbox refresh retries a failed write before admitting the notification.
    func flushCompletionAnnouncements() async {
        guard let automation, automation.inboxProjection.error == nil else { return }
        for pending in CockpitFinishedWork.pendingAnnouncements {
            guard let sessionID = pending.event.source.sessionID,
                  automation.inboxProjection.mirroredItems.contains(where: {
                      $0.id == pending.event.id && $0.event.source == pending.event.source
                  }) else { continue }
            CockpitFinishedWork.pendingAnnouncements.removeAll { $0.event.id == pending.event.id }
            let newlyNotified = CockpitFinishedGoals.admit(pending.marker)
            // A persisted marker is a prior notification receipt. It remains a receipt for this
            // completion, but must not produce another system notification after a retry.
            CockpitFinishedWork.presentation.recordNotification(
                sessionID: sessionID, marker: pending.marker,
            )
            guard newlyNotified else { continue }
            if pending.postsNotice {
                CockpitSessionNotices.post(
                    .init(kind: .goalReached, title: pending.event.title, body: pending.event.body),
                    sessionID: sessionID, now: pending.event.createdAt,
                )
            }
            if let orchestration {
                await orchestration.noteInChat("**" + pending.event.title + "** · " + pending.event.body)
            }
        }
    }

    func noteWorkerResultCompletions() {
        let links = CockpitWorkerLinks.shared.links
        defer { CockpitFinishedWork.reportedWorkers = links.mapValues(\.reported) }
        for (id, link) in links where link.reported && CockpitFinishedWork.reportedWorkers[id] == false {
            guard let session = workspaceSessions.first(where: { $0.id == id }),
                  link.reportedAt != nil else { continue }
            announceCompletion(
                session, marker: "report|" + link.delegationID, objective: nil,
                title: String(localized: "Ergebnis gemeldet", bundle: .main), postsNotice: false,
            )
        }
    }

    func openConnectedSession(_ id: SessionID) {
        guard workspaceSessions.contains(where: { $0.id == id }) else { return }
        openRecentSession(id)
    }
}
