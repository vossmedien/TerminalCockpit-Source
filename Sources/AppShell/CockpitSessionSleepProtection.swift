import AutomationDomain
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// Local claims supplement the fresh native catalog; none of these labels proves native idleness.
    func sleepProtection(
        _ session: WorkspaceSession, holdingTypingLock: Bool = false, ownsFrontendStop: Bool = false,
    ) -> SessionSleepLocalProtection {
        var blockers = Set<SessionSleepBlocker>()
        let resources = CockpitResourceComposition.shared
        let links = CockpitWorkerLinks.shared
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        if leadSleepDuty(session) {
            blockers.insert(.leadDuty)
        }
        if CockpitGlobalStopPolicy.shared.isStopped || scopeStopped(session)
            || CockpitScopeStopCenter.shared.blocksRestore(session: session.id, project: session.projectID) {
            blockers.insert(.userStop)
        }
        // A question the user still owes this session keeps it awake like its open one: asleep it
        // could not take the late answer, and the question would expire.
        blockers.formUnion(Self.sleepInteractionBlockers(
            session.id, selected: selectedSessionID, focused: focusedSessionID,
            waitsForUser: waitsForUser(session.id) || questionCenter.owesAnswer(to: session.id),
        ))
        blockers.formUnion(sleepDraftProtection(session, ownsFrontendStop: ownsFrontendStop))
        if !holdingTypingLock && CockpitTypingLock.isHeld(session.id)
            || runtimeStore.runtime(for: session.id)?.replacementInProgress == true
            || CockpitRestoreInFlight.sessions.contains(session.id)
            || CockpitSessionReopenControl.openingTargets[session.id] != nil
            || CockpitClaudeMigration.inFlight.contains(session.id)
            || windowRegistry.owner(of: session.id).map({ $0 != currentWindowID }) == true {
            blockers.insert(.ownerLease)
        }
        blockers.formUnion(sleepDeliveryProtection(session))
        return .init(
            blockers: blockers, isComplete: resources.inputJournalReady && sleepSchedulerCatalogIsComplete,
            observedAt: Date(), lastActivityAt: [
                lifecycle?.lastUserKeystroke,
                links.lastInputAt[session.id],
                resources.lastUse[session.id],
            ]
            .compactMap(\.self).max(),
        )
    }

    /// A visible tile and an open question stay warm, whatever the native catalog reports.
    static func sleepInteractionBlockers(
        _ id: SessionID, selected: UUID?, focused: UUID?, waitsForUser: Bool,
    ) -> Set<SessionSleepBlocker> {
        var blockers = Set<SessionSleepBlocker>()
        if selected == id.rawValue || focused == id.rawValue {
            blockers.insert(.focused)
        }
        if waitsForUser {
            blockers.insert(.question)
        }
        return blockers
    }

    /// A worker's own lease ends with its report: the lead's answer wakes it like any delivery.
    static func holdsOwnWorkerLease(_ link: WorkerLink?) -> Bool {
        link.map { !$0.reported } == true
    }

    private var sleepSchedulerCatalogIsComplete: Bool {
        guard let scheduling = automation?.scheduling, scheduling.error == nil else { return false }
        // The existing reader caps both catalogs at 200. A full page cannot exclude omitted owner claims.
        return scheduling.actions.count < 200 && scheduling.runs.count < 200
    }

    private func sleepDraftProtection(
        _ session: WorkspaceSession, ownsFrontendStop: Bool,
    ) -> Set<SessionSleepBlocker> {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        var blockers = Self.sleepInputBlockers(
            session.id, screen: !ownsFrontendStop || lifecycle?.existingProcessIdentity != nil
                ? lifecycle?.liveInputScreenText ?? "" : nil,
            inputGeneration: lifecycle?.userInputGeneration, startedThisRun: {
                let app = CockpitProcessAncestryStarts.startDate(of: ProcessInfo.processInfo.processIdentifier)
                return lifecycle?.processIdentifier.flatMap { CockpitProcessAncestryStarts.startDate(of: $0) }
                    .map { started in app.map { started >= $0 } ?? false } ?? false
            }, inView: lifecycle?.showsLiveScreen == true, running: lifecycle?.isRunning == true,
            currentProcess: lifecycle?.processIdentifier,
            // Any held lock, the sleep's own included: a delivery may not have rendered its paste yet, and
            // `holds` must not drop that entry (the sleep under its own lock refuses on it, as before).
            delivering: CockpitTypingLock.isHeld(session.id),
        )
        if CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID) {
            blockers.insert(.draft)
            CockpitSleepInputRead.addReason(session.id, "chat draft")
        }
        return blockers
    }

    /// TC#210: the tile's input line and the Cockpit's own unsent message. A draft the screen shows always
    /// holds; an unreadable line is read again every pass (`CockpitSleepInputRead`). The Cockpit's own message
    /// holds only while it can still stand in that input line (`ClaudeUnsentMessages.holds`, TC#183): `pending`
    /// alone held tiles whose message had long gone in. `screen` is nil after the sleep stopped the frontend.
    static func sleepInputBlockers(
        _ id: SessionID, screen: String?, inputGeneration: UInt64?, startedThisRun: () -> Bool, inView: Bool,
        running: Bool, currentProcess: Int32?, delivering: Bool, now: Date = Date(),
    ) -> Set<SessionSleepBlocker> {
        var blockers = Set<SessionSleepBlocker>(), reasons: [String] = []
        if let screen {
            let read = CockpitSleepInputRead.read(
                id, screen: screen, process: currentProcess, inputGeneration: inputGeneration,
                startedThisRun: startedThisRun, inView: inView, now: now,
            )
            if let blocker = read.blocker {
                blockers.insert(blocker)
            }
            reasons += read.reason.map { [$0] } ?? []
        }
        let ownMessage = CockpitReleasedWorkers.unsentMessageHold(
            id, running: running, currentProcess: currentProcess, inputScreen: screen ?? "",
            delivering: delivering, now: now,
        ) != nil
        if ownMessage {
            blockers.insert(.draft)
            reasons.append("own unsent message")
        }
        CockpitSleepInputRead.setReasons(id, reasons)
        return blockers
    }

    /// Which local source is unread; logged with a probe the incomplete read held.
    var sleepIncompleteCause: String? {
        if !CockpitResourceComposition.shared.inputJournalReady {
            return "input journal not ready"
        }
        guard let scheduling = automation?.scheduling else { return "scheduler not loaded" }
        if scheduling.error != nil {
            return "scheduler catalog failed"
        }
        return sleepSchedulerCatalogIsComplete ? nil : "scheduler catalog full"
    }

    private func sleepDeliveryProtection(_ session: WorkspaceSession) -> Set<SessionSleepBlocker> {
        let links = CockpitWorkerLinks.shared
        let resources = CockpitResourceComposition.shared
        var blockers = Set<SessionSleepBlocker>()
        if links.inputs[session.id]?.isEmpty == false || links.deliveringInputs.contains(session.id)
            || links.awaitingThread[session.id] != nil || CockpitSessionInputs.isDeliveringGoal(session.id)
            || links.approvals.contains(where: { $0.requester == session.id })
            || resources.starts.values.contains(where: { $0.sessionID == session.id && $0.isPending }) {
            blockers.insert(.dispatch)
        }
        // A lead's workers report into its queue and wake it; only other parents keep their children's lease.
        // A worker's own lease ends with its report: the lead's answer (change request, note) wakes it like
        // any delivery. Before 22.11.2026 an unaccepted report held it, and text workers were never accepted.
        let lead = isBoundProjectLead(session)
        if Self.holdsOwnWorkerLease(links.links[session.id])
            || !lead && links.links.values.contains(where: {
                $0.parent == session.id && (!$0.reported || $0.accepted != true)
            })
            || isReopenedProcessProtected(session, link: links.links[session.id]) {
            blockers.insert(.ownerLease)
        }
        if NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.target.sessionID == session.id &&
                ([.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase) || $0.receipt
                    .needsGoalObservation)
        }) || orchestration?.pendingWorkerReportAcknowledgements
            .contains(where: { $0.originSessionID == session.id }) == true {
            blockers.insert(.acknowledgement)
        }
        if automation?.scheduling.runs.contains(where: { run in
            guard !run.status.isTerminal else { return false }
            switch run.actionSnapshot.target {
            case let .session(target): return target.sessionID == session.id
            case let .project(id), let .orchestrator(id?): return id == session.projectID
            case .orchestrator(nil): return true
            }
        }) == true {
            blockers.insert(.schedulerLease)
        }
        return blockers
    }
}

/// TC#210, build 2037 on 3.12.2026: 122 agents ran at a ceiling of 24 and the log showed only "sleep held
/// unknown" for 20 minutes. A screen without a prompt row (a tile out of view, a full-screen dialog) read
/// neither as draft nor as empty, and the next pass read the same screen: the hold never ended. Now the line
/// is read again every pass; once it stayed unreadable for `grace` with no user input since it was last seen
/// empty, it reads as empty. User input is the view's manual input generation (keys, pastes, file drops,
/// dictation; never the Cockpit's own typing). Never seen empty, the CLI must have started in this app run
/// with no user input at all: a CLI from an earlier run may hold a draft typed there. A draft the screen
/// shows always holds, and once seen it holds until the line is seen empty again.
@MainActor
enum CockpitSleepInputRead {
    static let grace: TimeInterval = 60
    private static var unreadableSince: [SessionID: Date] = [:]
    /// The CLI and its view's input generation at the last visibly empty read; a new process brings a new
    /// view whose generation starts at 0 again, so a read under another process proves nothing.
    private static var emptyGeneration: [SessionID: (process: Int32?, generation: UInt64?)] = [:]
    private static var draftSeen: Set<SessionID> = []
    private static var reasons: [SessionID: String] = [:]

    /// Why the last read held this tile, by structure only (never the screen's text); nil when nothing did.
    static func reason(_ id: SessionID) -> String? {
        reasons[id]
    }

    static func setReasons(_ id: SessionID, _ parts: [String]) {
        reasons[id] = parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    static func addReason(_ id: SessionID, _ part: String) {
        setReasons(id, (reasons[id].map { [$0] } ?? []) + [part])
    }

    /// Forgets tiles that left the hot list.
    static func retain(_ ids: Set<SessionID>) {
        unreadableSince = unreadableSince.filter { ids.contains($0.key) }
        emptyGeneration = emptyGeneration.filter { ids.contains($0.key) }
        draftSeen = draftSeen.filter { ids.contains($0) }
        reasons = reasons.filter { ids.contains($0.key) }
    }

    static func read(
        _ id: SessionID, screen: String, process: Int32?, inputGeneration: UInt64?, startedThisRun: () -> Bool,
        inView: Bool, now: Date,
    ) -> (blocker: SessionSleepBlocker?, reason: String?) {
        if ClaudeUnsentMessages.isUserDraft(id, inputScreen: screen, process: process, generation: inputGeneration) {
            unreadableSince[id] = nil
            draftSeen.insert(id)
            return (.draft, "draft in input")
        }
        let prompt = screen.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("❯") || line.hasPrefix("›")
        }
        // A prompt row without a draft is a visibly empty input line; the running-turn hint reads as before.
        if prompt || ClaudeInputBox.hasSubmitted(in: screen) {
            if prompt {
                draftSeen.remove(id)
                emptyGeneration[id] = (process, inputGeneration)
            }
            unreadableSince[id] = nil
            return (nil, nil)
        }
        let since = unreadableSince[id] ?? now
        unreadableSince[id] = since
        let empty = emptyGeneration[id].flatMap { $0.process == process ? $0.generation : nil }
        let input = draftSeen.contains(id) || inputGeneration == nil
            || empty.map { $0 != inputGeneration } ?? (inputGeneration != 0 || !startedThisRun())
        guard input || now.timeIntervalSince(since) < grace else {
            if reasons[id]?.contains("input unreadable") == true {
                CockpitResourceSleepLog.logger.notice("""
                sleep input of \(id.rawValue.uuidString, privacy: .public) unreadable for \
                \(Int(now.timeIntervalSince(since)), privacy: .public) s without user input: read as empty
                """)
            }
            return (nil, nil)
        }
        return (
            .unknown,
            "input unreadable (screen \(screen.isEmpty ? "empty" : "without prompt row"), "
                + "in view \(inView), user input or older CLI \(input))",
        )
    }
}
