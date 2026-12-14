import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// Inputs a project lead has not taken in time. The vsmBooking lead's worker report waited 91 minutes
/// and its user's message 161 minutes, unseen, until another agent's note happened to reach it
/// (24.10.2026). Past the threshold the Cockpit wakes a sleeping lead and tries the input again at once
/// (a channel input over the lead's own socket, ahead of typed ones). It never types an input twice:
/// `unknown` stays unknown. Thresholds: the user's and the orchestrator's message 5 minutes, a report
/// or note 10 minutes (ADR 0044).
///
/// These are system events, no failed messages: on 31.10.2026 nine lines arrived in one second as
/// "Fehlgeschlagen" on the iPhone, most for a stopped lead that could not take them. A pass now writes
/// one line per lead. It reaches the user's conversation only when the user can do something about
/// it, once per input across restarts; everything else stays in the Cockpit's own timeline.
@MainActor
enum CockpitLeadDeliveryWatchdog {
    static let urgentThreshold: TimeInterval = 5 * 60
    static let threshold: TimeInterval = 10 * 60
    static let interval: TimeInterval = 60
    /// Older inputs were settled or reported before this app run; a restart must not flood the chat.
    static let horizon: TimeInterval = 6 * 60 * 60
    static let announcedKey = "cockpit.lead-watchdog.announced"
    static let openPhases: Set<NativeInstructionReceipt.Phase> = [.waiting, .sending, .submitted, .unknown]
    static var escalated = Set<String>()
    static var lastRun = Date.distantPast

    /// What a lead's overdue inputs can still expect.
    enum Standing: Equatable {
        /// Running, starting or waking: it takes them once its input is free.
        case reachable
        /// Neither running nor wakeable. Repeating changes nothing; they wait for its next start and
        /// expire after `CockpitWorkerLinks.waitingInputTTL` (ADR 0052).
        case stopped
        /// Closed on an account that keeps automatic work off; `CockpitLeadAccountNotice` tells the user.
        case held
    }

    static func limit(for record: NativeInstructionRecord) -> TimeInterval {
        [SessionInputSender.user.rawValue, SessionInputSender.orchestrator.rawValue]
            .contains(record.senderIdentifier) ? urgentThreshold : threshold
    }

    /// Not yet taken by the lead's native session, past its limit, not escalated in this phase.
    static func overdue(
        _ records: [NativeInstructionRecord], leads: Set<SessionID>, now: Date,
    ) -> [NativeInstructionRecord] {
        records.filter { record in
            let receipt = record.receipt
            return leads.contains(receipt.target.sessionID) && receipt.launchPlan == nil
                && openPhases.contains(receipt.phase)
                && now.timeIntervalSince(receipt.queuedAt) >= limit(for: record)
                && now.timeIntervalSince(receipt.queuedAt) < horizon
                && !escalated.contains(key(record))
        }.sorted { $0.receipt.queuedAt < $1.receipt.queuedAt }
    }

    static func key(_ record: NativeInstructionRecord) -> String {
        record.receipt.intentID + "|" + record.receipt.phase.rawValue
    }

    static func isFromUser(_ record: NativeInstructionRecord) -> Bool {
        record.senderIdentifier == SessionInputSender.user.rawValue
    }

    /// The user can start a stopped lead and owns their own message; a report to a busy lead needs
    /// nobody, and a held lead has its own line. Those stay in the timeline.
    static func reachesUser(_ inputs: [NativeInstructionRecord], standing: Standing) -> Bool {
        standing == .stopped || (standing == .reachable && inputs.contains(where: isFromUser))
    }

    /// What the user hears of once. A stopped lead is one fact however many inputs reach it, so a
    /// report every few minutes writes no line of its own; everything else is one mark per input.
    static func announcementMarks(_ inputs: [NativeInstructionRecord], standing: Standing) -> Set<String> {
        guard standing == .stopped, let lead = inputs.first?.receipt.target.sessionID else {
            return Set(inputs.map(\.receipt.intentID))
        }
        return [stoppedMark(lead)]
    }

    static func stoppedMark(_ lead: SessionID) -> String {
        "stopped:" + lead.rawValue.uuidString
    }

    /// The marks that still mean something: an input still open, a lead that still holds one.
    static func openMarks(_ records: [NativeInstructionRecord]) -> Set<String> {
        let open = records.filter { openPhases.contains($0.receipt.phase) }
        return Set(open.map(\.receipt.intentID)).union(open.map { stoppedMark($0.receipt.target.sessionID) })
    }

    /// True when `marks` hold one the user has not heard of yet. Survives a restart, which reset
    /// `escalated` and repeated every line. Only `open` marks are kept, so the store stays small.
    static func claimAnnouncement(
        _ marks: Set<String>, open: Set<String>, key: String = announcedKey, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        !claimFresh(marks, open: open, key: key, defaults: defaults).isEmpty
    }

    /// The marks not yet told, now stored as told.
    static func claimFresh(
        _ marks: Set<String>, open: Set<String>, key: String = announcedKey, defaults: UserDefaults = .cockpit,
    ) -> Set<String> {
        let known = Set(defaults.stringArray(forKey: key) ?? [])
        defaults.set(Array(known.intersection(open).union(marks)).sorted(), forKey: key)
        return marks.subtracting(known)
    }

    /// Promises only what the input can still expect: an unsettled one is never sent again, so it
    /// waits for neither a start nor the 24 hours.
    static func userLine(
        _ inputs: [NativeInstructionRecord], standing: Standing, lead: String, minutes: Int,
    ) -> String {
        let waiting = inputs.filter { $0.receipt.phase == .waiting }
        var parts: [String] = []
        if standing == .stopped, !waiting.isEmpty {
            parts.append(stoppedLine(count: waiting.count, lead: lead))
        } else if waiting.contains(where: isFromUser) {
            parts.append(String(
                localized: """
                Deine Nachricht an \(lead) wartet seit \(minutes) min. Der Lead nimmt sie an, sobald er frei ist.
                """,
                bundle: .main,
            ))
        }
        let unsettled = inputs.count - waiting.count
        if unsettled > 0 {
            parts.append(String(
                localized: "Ungeklärt an \(lead): \(unsettled), nicht erneut gesendet, damit nichts doppelt ankommt.",
                bundle: .main,
            ))
        }
        return parts.joined(separator: " ")
    }

    private static func stoppedLine(count: Int, lead: String) -> String {
        let waiting = count == 1
            ? String(localized: "Eine Nachricht wartet", bundle: .main)
            : String(localized: "\(count) Nachrichten warten", bundle: .main)
        return waiting + " " + String(
            localized: """
            auf den gestoppten Lead \(lead). Sie kommen an, sobald du ihn startest, \
            und verfallen sonst nach 24 Stunden.
            """,
            bundle: .main,
        )
    }

    static func timelineLine(
        _ inputs: [NativeInstructionRecord], lead: String, minutes: Int, retried: Bool,
    ) -> String {
        let unsettled = inputs.filter { $0.receipt.phase != .waiting }.count
        var line = String(
            localized: "Zustellung an \(lead): \(inputs.count) offen, längstens seit \(minutes) min.",
            bundle: .main,
        )
        if retried {
            line += " " + String(localized: "Erneut versucht.", bundle: .main)
        }
        if unsettled > 0 {
            line += " " + String(
                localized: "\(unsettled) nicht erneut gesendet, um Doppelungen zu vermeiden.", bundle: .main,
            )
        }
        if let reason = inputs.compactMap(\.receipt.detail).first {
            line += " " + String(localized: "Grund: \(reason)", bundle: .main)
        }
        return line
    }
}

extension CockpitRootView {
    /// Called from the delivery loop; runs at most once a minute.
    func escalateOverdueLeadInputs(now: Date = Date()) {
        guard now.timeIntervalSince(CockpitLeadDeliveryWatchdog.lastRun) >= CockpitLeadDeliveryWatchdog.interval
        else { return }
        CockpitLeadDeliveryWatchdog.lastRun = now
        let leads = Set(workspaceSessions.map(\.id).filter(isProjectLeadTile))
        let records = Array(NativeInstructionJournal.shared.records.values)
        let overdue = CockpitLeadDeliveryWatchdog.overdue(records, leads: leads, now: now)
        for (id, inputs) in Dictionary(grouping: overdue, by: \.receipt.target.sessionID) {
            inputs.forEach { CockpitLeadDeliveryWatchdog.escalated.insert(CockpitLeadDeliveryWatchdog.key($0)) }
            escalateOverdueLeadInputs(inputs, lead: id, records: records, now: now)
        }
        announceLeadAccountHolds(leads: leads, records: records)
    }

    private func escalateOverdueLeadInputs(
        _ inputs: [NativeInstructionRecord], lead id: SessionID, records: [NativeInstructionRecord], now: Date,
    ) {
        guard let lead = workspaceSessions.first(where: { $0.id == id }) else { return }
        let standing = overdueLeadStanding(id, waits: inputs.contains { $0.receipt.phase == .waiting })
        let waiting = inputs.filter { $0.receipt.phase == .waiting }
        if standing == .reachable {
            for record in waiting {
                CockpitWorkerLinks.shared.queueNativeInstruction(record)
                NativeChannelDeclines.clear(record.receipt.intentID)
            }
            if !waiting.isEmpty {
                CockpitWorkerLinks.shared.lastInputAt[id] = nil
            }
        }
        for record in inputs {
            let intent = record.receipt.intentID
            let phase = record.receipt.phase.rawValue
            let state = String(describing: standing)
            CockpitOrchestrationLog.logger.notice(
                "lead watchdog \(intent, privacy: .public) \(phase, privacy: .public) \(state, privacy: .public)",
            )
        }
        announceOverdueLeadInputs(
            inputs, lead: lead, standing: standing, retried: standing == .reachable && !waiting.isEmpty,
            records: records, now: now,
        )
    }

    private func announceOverdueLeadInputs(
        _ inputs: [NativeInstructionRecord], lead: WorkspaceSession, standing: CockpitLeadDeliveryWatchdog.Standing,
        retried: Bool, records: [NativeInstructionRecord], now: Date,
    ) {
        let label = SessionDisplayName.label(for: lead, among: workspaceSessions)
        let oldest = inputs.map(\.receipt.queuedAt).min() ?? now
        let minutes = Int(now.timeIntervalSince(oldest) / 60)
        let open = CockpitLeadDeliveryWatchdog.openMarks(records)
        let marks = CockpitLeadDeliveryWatchdog.announcementMarks(inputs, standing: standing)
        guard CockpitLeadDeliveryWatchdog.reachesUser(inputs, standing: standing),
              CockpitLeadDeliveryWatchdog.claimAnnouncement(marks, open: open) else {
            let text = CockpitLeadDeliveryWatchdog.timelineLine(inputs, lead: label, minutes: minutes, retried: retried)
            Task {
                await orchestration?.noteSessionEvent(
                    text, sessionID: lead.id, sessionTitle: "\(lead.project) · \(lead.session)",
                    failed: false, event: true,
                )
            }
            return
        }
        // Everything still open for this lead, not only what came overdue in this pass.
        let held = records.filter {
            $0.receipt.target.sessionID == lead.id && $0.receipt.launchPlan == nil
                && CockpitLeadDeliveryWatchdog.openPhases.contains($0.receipt.phase)
                && now.timeIntervalSince($0.receipt.queuedAt) < CockpitLeadDeliveryWatchdog.horizon
        }
        let text = CockpitLeadDeliveryWatchdog.userLine(
            standing == .stopped ? held : inputs, standing: standing, lead: label, minutes: minutes,
        )
        Task { await orchestration?.noteForUser(text) }
    }

    /// A stopped lead stays stopped however often the Cockpit tries; only a wake or start changes it.
    private func overdueLeadStanding(_ id: SessionID, waits: Bool) -> CockpitLeadDeliveryWatchdog.Standing {
        let lifecycle = runtimeStore.runtime(for: id)?.lifecycle
        if lifecycle?.isRunning == true || lifecycle?.state == .starting {
            return .reachable
        }
        if CockpitResourceComposition.shared.isResuming(id) {
            return .reachable
        }
        // A closed tile reads as pending; on 31.10.2026 that called 20 leads reachable that no wake could start.
        let session = workspaceSessions.first { $0.id == id }
        if session.flatMap(leadAccountHold) != nil {
            return .held
        }
        if session?.restoration == .pending {
            return .reachable
        }
        return waits && wakeSleepingSession(id, trigger: .delivery) ? .reachable : .stopped
    }
}
