import ClaudeCLIAdapter
import CoreDomain
import Foundation
import ProjectFeature

/// Claude processes whose inbox did not take a message (a `crossSessionInbound: "refuse"` setting,
/// Claude Code's remote kill switch): later texts go straight to the typed path, for a while.
@MainActor
enum CockpitRefusingInboxes {
    /// A refusal lapses after this and the socket is tried again. One dropped message is no lasting
    /// setting: held for the whole process, it left a lead working without a pause typed-only, and
    /// every note behind it expired unsent until a restart (21.11.2026, build 1994). Long enough
    /// that a refusing inbox is not asked on every queue round.
    nonisolated static let lapse: TimeInterval = 10 * 60
    static var processes = Refusals()

    static func key(_ pid: Int32) -> String {
        "\(pid)@\(ProcessAncestry.startDate(of: pid)?.timeIntervalSince1970 ?? 0)"
    }

    /// Process keys with the time their inbox refused; one is contained until `lapse` has passed.
    struct Refusals {
        private var since = [String: Date]()

        func contains(_ process: String, at now: Date = Date()) -> Bool {
            since[process].map { now.timeIntervalSince($0) < CockpitRefusingInboxes.lapse } ?? false
        }

        mutating func insert(_ process: String, at now: Date = Date()) {
            since = since.filter { now.timeIntervalSince($0.value) < CockpitRefusingInboxes.lapse }
            since[process] = now
        }

        mutating func remove(_ process: String) {
            since[process] = nil
        }
    }
}

/// TC#302: a refusal mark sends a tile's notes to the typed lane, which an idle tile out of view without a
/// prompt row never offers; one wrong "not delivered" held eleven notes of a lead for twelve minutes. A note
/// that waited `after` lifts the mark (the typed lane had its minute), at most once a minute per tile. The
/// socket never types, so a draft in the input line stays untouched; a refusal that holds sets the mark again.
@MainActor
enum NoteChannelReopen {
    static let after: TimeInterval = 60
    static var lastReopen = [SessionID: Date]()

    static func reopens(waited: TimeInterval, marked: Bool, lastReopen: Date?, now: Date) -> Bool {
        marked && waited >= after && now.timeIntervalSince(lastReopen ?? .distantPast) >= after
    }

    @discardableResult
    static func reopen(note: String, admittedAt: Date, tile: SessionID, pid: Int32, now: Date = Date()) -> Bool {
        let key = CockpitRefusingInboxes.key(pid)
        let waited = now.timeIntervalSince(admittedAt)
        guard reopens(
            waited: waited, marked: CockpitRefusingInboxes.processes.contains(key, at: now),
            lastReopen: lastReopen[tile], now: now,
        ) else { return false }
        lastReopen[tile] = now
        CockpitRefusingInboxes.processes.remove(key)
        CockpitOrchestrationLog.logger.notice("""
        note \(note, privacy: .public) held \(Int(waited), privacy: .public) s: socket of \
        \(tile.rawValue.uuidString, privacy: .public) marked refusing, tried again
        """)
        return true
    }
}

/// TC#268 P5 (`docs/board/inventar-268-2026-12-04.md`, W3 and W14): a text a Claude tile's own channel
/// cannot take is still typed, with its sender header, but never silently. Its receipt reads
/// „getippt (Fallback): <Grund>“ and the chat tells its sender once why and where it waits (the
/// pattern of `noteTypedBrief`). Auto mode stays typed on purpose (ADR 0027) and is named as such.
@MainActor
enum ClaudeTypedFallback {
    enum Reason: String {
        case noSocket = "kein Sitzungskanal der Kachel erreichbar"
        case refusingInbox = "der Posteingang der Kachel nimmt keine Kanalnachrichten an"
        case openDialog = "in der Kachel ist ein Dialog offen"
        case noUserChannel = "die Kachel hat keinen Nutzerkanal (älterer Start oder API-Kachel)"
        case autoMode = "die Kachel läuft im Auto-Modus"
        case unconfirmed = "der Kanal hat den Empfang nicht bestätigt"
        case fileUnwritable = "die Übergröße ließ sich nicht als Datei ablegen"
        case notReady = "der Kanal der Kachel war nicht bereit (Start oder belegte Eingabe)"

        init(_ error: Error) {
            self = switch error as? ClaudePeerUnavailable {
            case .autoMode: .autoMode
            case .tooLong: .fileUnwritable
            default: .noSocket
            }
        }
    }

    /// Keys of fallbacks already told (intent, or tile and text); one notice each per app run.
    static var told = Set<String>()
    /// Journal inputs whose receipt was marked once: the typed lane's own wait details stay after that.
    static var marked = Set<String>()
    /// Why the last relay to a tile came back `.unavailable` (`relayOverOwnChannel`).
    static var relayReasons = [SessionID: Reason]()

    nonisolated static let marker = "getippt (Fallback): "

    nonisolated static func receipt(_ reason: Reason) -> String {
        marker + reason.rawValue
    }

    nonisolated static func names(_ detail: String?) -> Bool {
        detail?.hasPrefix(marker) == true
    }

    nonisolated static func hold(_ reason: Reason, sender: SessionInputSender) -> String {
        if reason == .openDialog {
            return "Halt: Sie geht in den offenen Dialog, sobald in der Kachel niemand tippt."
        }
        return sender == .user
            ? "Halt: Sie wartet auf die freie Eingabe der Kachel (kein Entwurf, kein Dialog) und wird dann eingegeben."
            : "Halt: Sie wartet auf die freie Eingabe der Kachel (kein Entwurf, kein Dialog) und wird dann mit "
            + "Absenderkopf eingegeben."
    }

    nonisolated static func notice(
        label: String, sender: SessionInputSender, reason: Reason, firstMessage: Bool = false,
    ) -> String {
        let subject = switch sender {
        case _ where firstMessage: "Erstnachricht"
        case .user: "Deine Nachricht"
        case .orchestrator: "Nachricht des Orchestrators"
        case .cockpit: "Mitteilung des Cockpits"
        case .peer: "Notiz"
        }
        return "[Cockpit] \(subject) an \(label): \(receipt(reason)). \(hold(reason, sender: sender))"
    }
}

extension CockpitRootView {
    /// Says once per `key` in the chat that a text for `session` is typed and why. False: told before.
    @discardableResult
    func noteTypedFallback(
        key: String, reason: ClaudeTypedFallback.Reason, sender: SessionInputSender, session: WorkspaceSession,
        firstMessage: Bool = false,
    ) async -> Bool {
        if ClaudeTypedFallback.told.count > 2000 {
            ClaudeTypedFallback.told.removeAll()
            ClaudeTypedFallback.marked.removeAll()
        }
        guard ClaudeTypedFallback.told.insert(key).inserted else { return false }
        let detail = ClaudeTypedFallback.receipt(reason)
        CockpitOrchestrationLog.logger.notice("""
        typed fallback \(key, privacy: .public) to \(session.id.rawValue, privacy: .public): \
        \(detail, privacy: .public)
        """)
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        await orchestration?.noteSessionEvent(
            ClaudeTypedFallback.notice(label: label, sender: sender, reason: reason, firstMessage: firstMessage),
            sessionID: session.id, sessionTitle: "\(session.project) · \(session.session)", failed: false,
        )
        return true
    }

    /// A journal input left for the typed lane: its waiting receipt names the fallback, its sender hears it.
    /// A worker's first brief has its own notice to the delegation's owner (`noteTypedBrief`).
    func noteTypedFallback(_ intentID: String, reason: ClaudeTypedFallback.Reason) async {
        let journal = NativeInstructionJournal.shared
        guard let record = journal.records[intentID], record.receipt.phase == .waiting,
              let session = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
              session.isClaudeSession, ClaudeTypedFallback.marked.insert(intentID).inserted else { return }
        let detail = ClaudeTypedFallback.receipt(reason)
        if record.receipt.detail != detail {
            _ = try? await journal.transition(intentID, to: .waiting, detail: detail, expectedReceipt: record.receipt)
        }
        guard !NativeBriefChannel.rides(record) else { return }
        let sender = SessionInputSender(rawValue: record.senderIdentifier) ?? .cockpit
        await noteTypedFallback(key: "native:" + intentID, reason: reason, sender: sender, session: session)
    }

    /// A brief told typed (`noteTypedBrief`) names it in its receipt too, unless its send named a reason.
    func noteTypedBriefFallback(_ intentID: String, reason: ClaudeTypedFallback.Reason) async {
        guard NativeBriefChannel.told.contains(intentID),
              !ClaudeTypedFallback.names(NativeInstructionJournal.shared.records[intentID]?.receipt.detail)
        else { return }
        await noteTypedFallback(intentID, reason: reason)
    }

    /// A relay the tile's channel did not take is typed with its header: the chat says once per tile and
    /// text why (TC#268 P5). Not under a stop: then nothing is typed.
    func noteTypedRelay(_ text: String, sender: SessionInputSender, session: WorkspaceSession) async {
        guard session.isClaudeSession, CockpitGlobalStopPolicy.shared.workPermit() != nil else { return }
        let pid = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
        let refused = pid.map { CockpitRefusingInboxes.processes.contains(CockpitRefusingInboxes.key($0)) } == true
        // No reason kept: the wait for a starting or busy tile ran out, with or without its socket.
        let open: ClaudeTypedFallback.Reason = nativeChannelOpen(session) ? .notReady : .noSocket
        await noteTypedFallback(
            key: "relay:\(session.id.rawValue):\(sender.rawValue):\(text.hashValue)",
            reason: ClaudeTypedFallback.relayReasons[session.id] ?? (refused ? .refusingInbox : open),
            sender: sender, session: session,
        )
    }

    func claudePeerTile(_ session: WorkspaceSession, pid: Int32) -> ClaudePeerTile {
        ClaudePeerTile(
            pid: pid,
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
            conversation: session.threadID.flatMap(UUID.init(uuidString:)),
            workingDirectory: URL(fileURLWithPath: session.path),
            launchedBypass: ClaudeSessionSupport.permissionMode(for: session.permissions) == .bypassPermissions,
        )
    }
}
