import CoreDomain
import Foundation
import InstructionFeature
import ProjectFeature
import SessionFeature
import UsageFeature

enum StartPreflightResume {
    case focus(recordsManualOpen: Bool)
    case openChat
    case retry
}

/// One manual start request waiting for the Startklarheit confirmation. The session value is the
/// same one the caller wanted to focus; no runtime, latch or manual-start marker has been touched.
struct PendingStartPreflight: Identifiable {
    let id = UUID()
    let session: WorkspaceSession
    let resume: StartPreflightResume
}

/// A catalog or picker open that has not materialized its target yet. It resumes through the same
/// `executeOpen` call only after the user has seen the local checkout report.
struct PendingStartPreflightOpen: Identifiable {
    let id = UUID()
    let request: PendingSessionOpen
    let placement: PendingSessionOpen.Placement
    let interruptCurrent: Bool
    let interruptSelected: Bool
    let reviewedPermissions: SessionPermissionConfiguration?
}

extension CockpitRootView {
    /// Only a manual open of a session that is not already running asks for the preflight. The
    /// dedicated imported-account, failed-restore and scope-stop flows keep their own confirmations.
    func startPreflightNeeded(for session: WorkspaceSession, startsFresh: Bool = false) -> Bool {
        guard !scopeStopped(session) else { return false }
        guard !requiresImportedSessionReview(session) else { return false }
        if case .failed = session.restoration {
            return false
        }
        if !startsFresh, session.restoration == .none, session.threadID == nil {
            return false
        }
        return runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
    }

    @discardableResult
    func requestStartPreflight(
        for session: WorkspaceSession,
        resume: StartPreflightResume,
        startsFresh: Bool = false,
    ) -> Bool {
        guard startPreflightNeeded(for: session, startsFresh: startsFresh) else { return false }
        pendingStartPreflight = PendingStartPreflight(session: session, resume: resume)
        return true
    }

    func startPreflightInput(for session: WorkspaceSession) -> StartPreflightInput {
        StartPreflightInput(
            sessionID: session.id,
            sessionName: session.session,
            path: SessionWorkingDirectoryPath.canonicalURL(session.path).path,
            otherRunningSessions: otherRunningSessions(in: session.path, excluding: session.id),
            instructionWarnings: session.instructions.sources
                .filter(\.state.needsAttention)
                .map(\.displayPath),
            usage: preflightUsage(for: session.accountID),
            writerConflicts: writerConflicts(for: session),
        )
    }

    func startPreflightInput(
        for request: PendingSessionOpen,
        placement: PendingSessionOpen.Placement? = nil,
    ) -> StartPreflightInput {
        let path = SessionWorkingDirectoryPath.canonicalURL(
            request.reference.workingDirectory,
        ).path
        return StartPreflightInput(
            sessionID: SessionID(),
            sessionName: request.reference.title,
            path: path,
            otherRunningSessions: otherRunningSessions(in: path),
            instructionWarnings: [],
            usage: preflightUsage(for: request.reference.account.id),
            writerConflicts: catalogWriterConflicts(for: request, placement: placement ?? request.placement),
        )
    }

    private func otherRunningSessions(
        in path: String, excluding sessionID: SessionID? = nil,
    ) -> [StartPreflightInput.OtherSession] {
        let canonicalPath = SessionWorkingDirectoryPath.canonicalURL(path).path
        return workspaceSessions.compactMap { candidate in
            guard candidate.id != sessionID,
                  SessionWorkingDirectoryPath.canonicalURL(candidate.path).path == canonicalPath,
                  runtimeStore.runtime(for: candidate.id)?.lifecycle.isRunning == true
            else { return nil }
            return StartPreflightInput.OtherSession(id: candidate.id, name: candidate.session)
        }
    }

    private func writerConflicts(for session: WorkspaceSession) -> [String] {
        var conflicts: [String] = []
        if CockpitTypingLock.isHeld(session.id) {
            conflicts.append(String(
                localized: "Ein anderer Schreibvorgang hält diese Session gerade.",
                bundle: .main,
            ))
        }
        if CockpitRestoreInFlight.sessions.contains(session.id) {
            conflicts.append(String(
                localized: "Für diese Session läuft bereits eine Wiederherstellung.",
                bundle: .main,
            ))
        }
        if CockpitSessionReopenControl.openingTargets[session.id] != nil {
            conflicts.append(String(
                localized: "Eine andere Wiedereröffnung hält diese Session.",
                bundle: .main,
            ))
        }
        if CockpitWorkerLinks.shared.deliveringInputs.contains(session.id) {
            conflicts.append(String(
                localized: "Eine Eingabe wird gerade an diese Session übergeben.",
                bundle: .main,
            ))
        }
        return conflicts
    }

    private func catalogWriterConflicts(
        for request: PendingSessionOpen, placement: PendingSessionOpen.Placement,
    ) -> [String] {
        guard placement == .currentTile,
              CockpitTypingLock.isHeld(request.current.id)
        else { return [] }
        let message = String(
            localized: "Die aktuelle Kachel hält gerade eine Eingabe; der Wechsel würde sie unterbrechen.",
            bundle: .main,
        )
        return [message]
    }

    private func preflightUsage(for accountID: AccountID) -> StartPreflightUsage {
        guard let state = usageController.state(for: accountID) else { return .unknown }
        switch state {
        case .loading:
            return .loading
        case let .fresh(snapshot):
            return .fresh(remainingPercent: remainingPercent(snapshot), plan: snapshot.plan)
        case let .stale(snapshot):
            return .stale(remainingPercent: remainingPercent(snapshot), plan: snapshot.plan)
        case let .unavailable(message):
            return .unavailable(message)
        case let .authRequired(message):
            return .authRequired(message)
        }
    }

    private func remainingPercent(_ snapshot: AccountUsageSnapshot) -> Int? {
        let windows = [snapshot.primary, snapshot.secondary]
            + snapshot.extraWindows.filter(\.countsAsPlanLimit).map(\.window)
        guard let remaining = UsageQuota.remaining(windows, at: Date()) else { return nil }
        return UsageQuota.wholePercent(remaining)
    }
}
