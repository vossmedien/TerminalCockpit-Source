import CoreDomain
import Foundation
import Observation

/// A goal the Cockpit took back from a Claude session that only kept saying it waits: every
/// round of Claude's goal check costs a model turn, so the goal is cleared, kept here and set
/// again once the user answers or chooses to continue.
struct ClaudeGoalWait: Codable, Equatable {
    let goal: String
    /// The session's last words, i.e. what it waits for.
    let waitingFor: String
    var since: Date
    /// Optional for backward-compatible decoding of existing automatic waits.
    var manual: Bool?
    var binding: SessionGoalBinding?
    var pauseConfirmed: Bool?
    /// The next run of an active schedule bound to exactly this session, refreshed on every pass of
    /// the loop check: the session waits for that wake, not for the user (DAF35F, 19.10.2026).
    var scheduledWake: Date?
    /// The named condition a parked goal waits for (TC#305, `CockpitParkedGoals`): a `cockpit_wait_for` ID or
    /// "lead". Nil for every other pause.
    var parkedOn: String?

    var isManual: Bool {
        manual == true
    }

    /// Only a wait that asks nothing of the user: "Ich warte auf das Wecken am 21.10." does, a
    /// question or an approval beside a schedule stays the user's.
    func waitsOnSchedule(now: Date = Date()) -> Bool {
        scheduledWake.map { $0 > now } == true && !Self.addressesUser(waitingFor)
    }

    /// The Cockpit's own pause of a session that only waited, not the user's: a run of a schedule
    /// bound to the session is the wake it waits for and may be delivered into it.
    var yieldsToSchedule: Bool {
        !isManual && (parkedOn != nil || !Self.addressesUser(waitingFor))
    }

    func matches(_ session: WorkspaceSession) -> Bool {
        binding?.matches(session) ?? !isManual
    }

    /// The same wait after its `/goal clear` relaunched Claude: only `since` moves. A rebuilt wait lost
    /// `parkedOn`, so a goal parked on `cockpit_wait_for` rang as a user question (TC#354, Q696/Q702).
    func relaunched(since: Date) -> ClaudeGoalWait {
        var copy = self
        copy.since = since
        return copy
    }
}

/// Kept in the user defaults so a restart neither forgets the goal nor asks again, and readable
/// off the main actor for the coordinator's picture of the session.
enum CockpitClaudeGoalWaits {
    static let key = "cockpit.claude.goal-waits"
    /// The answer that only sets the goal again.
    static var resumeAnswer: String {
        String(localized: "Ziel fortsetzen", bundle: .main)
    }

    private static let decoded = DefaultsDecodeCache<[String: ClaudeGoalWait]>()

    static func all(defaults: UserDefaults = .cockpit) -> [String: ClaudeGoalWait] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return decoded.value(data, defaults: defaults) {
            try JSONDecoder().decode([String: ClaudeGoalWait].self, from: $0)
        } ?? [:]
    }

    static func wait(for sessionID: SessionID, defaults: UserDefaults = .cockpit) -> ClaudeGoalWait? {
        all(defaults: defaults)[sessionID.rawValue.uuidString]
    }

    static func set(_ wait: ClaudeGoalWait?, for sessionID: SessionID, defaults: UserDefaults = .cockpit) {
        var stored = all(defaults: defaults)
        let previous = stored[sessionID.rawValue.uuidString]
        stored[sessionID.rawValue.uuidString] = wait
        defaults.set(try? JSONEncoder().encode(stored), forKey: key)
        if previous != wait {
            Task { @MainActor in CockpitClaudeGoalWaitChanges.shared.revision &+= 1 }
        }
    }

    /// The open Claude tiles the waits were last kept for.
    @MainActor static var retainedFor: Set<SessionID>?

    /// Drops the waits of sessions no open Claude tile shows: never shown again, they stayed stored
    /// (two of deleted sessions since 06.10.2026). A manual pause of a closed tile keeps its goal for
    /// a restore. Only when the open tiles changed, i.e. at start and on close.
    @MainActor static func retain(open: Set<SessionID>, workspace: Set<SessionID>, defaults: UserDefaults = .cockpit) {
        guard retainedFor != open else { return }
        retainedFor = open
        let stored = all(defaults: defaults)
        let kept = stored.filter { key, wait in
            guard let id = UUID(uuidString: key).map(SessionID.init(rawValue:)), workspace.contains(id)
            else { return false }
            return open.contains(id) || wait.isManual
        }
        guard kept.count != stored.count else { return }
        defaults.set(try? JSONEncoder().encode(kept), forKey: key)
        CockpitClaudeGoalWaitChanges.shared.revision &+= 1
    }

    /// The question shown once as popup and notification; stable, so it is posted only once.
    static func question(for wait: ClaudeGoalWait) -> String {
        let headline = String(
            localized: "Die Session wartet auf dich; ihr Ziel ist pausiert, damit sie keine Runden verbraucht.",
            bundle: .main,
        )
        return headline + "\n\n" + String(wait.waitingFor.prefix(600))
    }

    /// What the coordinator reads about the session instead of prompting it again.
    static func coordinatorNote(for wait: ClaudeGoalWait) -> String {
        if wait.isManual {
            return "Cockpit: Nutzer hat das Ziel manuell pausiert. Condition bewahrt; "
                + "nicht anstoßen oder automatisch fortsetzen."
        }
        if let wake = wait.scheduledWake, wait.waitsOnSchedule() {
            return "Cockpit: Ziel „\(wait.goal.prefix(200))“ pausiert, die Session wartet auf ihren Zeitplan "
                + "(nächster Lauf \(wake.ISO8601Format())). Keine Nutzerfrage: nicht anstoßen, "
                + "der Zeitplan weckt sie."
        }
        if let target = wait.parkedOn {
            return "Cockpit: Ziel „\(wait.goal.prefix(200))“ geparkt, die Session wartet auf "
                + (target == CockpitParkedGoals.leadTarget ? "eine Notiz ihres Leads" : "cockpit_wait_for \(target)")
                + ". Keine Nutzerfrage: nicht anstoßen, das Cockpit setzt das Ziel bei Notiz oder Weckruf fort."
        }
        if wait.waitsOnAgent {
            return "Cockpit: Ziel „\(wait.goal.prefix(200))“ pausiert, die Session wartet auf den Orchestrator "
                + "oder eine andere Session (\(wait.waitingFor.prefix(300))). Keine Nutzerfrage: liefere die "
                + "fehlende Rückmeldung oder Instruktion, kläre den Owner oder setze das Ziel fort."
        }
        return "Cockpit: Ziel „\(wait.goal.prefix(200))“ pausiert, die Session wartet auf den Nutzer "
            + "(\(wait.waitingFor.prefix(300))). "
            + "Der Nutzer ist schon benachrichtigt: nicht anstoßen und keine eigene Frage dazu stellen."
    }
}

extension ClaudeGoalWait {
    /// The session waits for the orchestrator, a lead, a worker or another session, not for the user
    /// ("Ich warte auf die Rückmeldung von terminalcockpit-26."): no decision of theirs, so no card
    /// "braucht deine Entscheidung" (13.10.2026); the coordinator resolves it. Anything that asks or
    /// addresses the user stays the user's.
    var waitsOnAgent: Bool {
        parkedOn != nil || Self.waitsOnAgent(waitingFor)
    }

    static func waitsOnAgent(_ text: String) -> Bool {
        let lower = text.lowercased()
        let words = Set(lower.split { !$0.isLetter }.map(String.init))
        let agentWords: Set = [
            "orchestrator", "orchestrators", "koordinator", "coordinator", "lead", "leads", "worker", "workers",
            "delegation", "handback", "handoff", "ergebnisinstruktion",
        ]
        let agentPhrases = ["rückmeldung von", "antwort von", "report von", "bericht von", "anderen session"]
        return !addressesUser(text)
            && (!words.isDisjoint(with: agentWords) || agentPhrases.contains { lower.contains($0) })
    }

    /// In doubt a wait stays the user's: any question, any form of address (du, Sie, ihr, you), and
    /// any approval or decision, whoever is named beside it.
    static func addressesUser(_ text: String) -> Bool {
        let lower = text.lowercased()
        let words = Set(lower.split { !$0.isLetter }.map(String.init))
        let userWords: Set = [
            "du", "dich", "dir", "dein", "deine", "deinen", "deiner", "deines", "deinem", "sie", "ihnen", "ihr",
            "ihre", "ihren", "ihrer", "ihres", "ihrem", "euch", "euer", "eure", "nutzer", "nutzerin", "user",
            "you", "your", "yours", "yourself", "freigabe", "approval", "approve", "entscheidung", "decision",
            "bestätigung", "confirm", "confirmation", "zustimmung", "erlaubnis", "permission",
        ]
        return lower.contains("?") || !words.isDisjoint(with: userWords)
    }
}

/// Waits live in the user defaults, which views cannot observe. Views that show a wait read this
/// counter, so the session grid (which skips unchanged data, `WorkspaceOverview+Equatable`) redraws.
@MainActor @Observable
final class CockpitClaudeGoalWaitChanges {
    static let shared = CockpitClaudeGoalWaitChanges()
    var revision = 0
}
