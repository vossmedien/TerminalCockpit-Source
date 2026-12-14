import CoreDomain
import Foundation

/// A coordinator action carried out by the Cockpit through the same paths the user has.
public struct OrchestratorAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case startSession = "session_starten"
        /// Sends one project-specific user request to its persistent project lead.
        case projectTask = "projekt_auftrag"
        /// Creates a user-requested folder below the canonical project root, then registers it.
        case createProject = "projekt_anlegen"
        /// A new project-independent chat with its own folder (ADR 0026).
        case startChat = "chat_starten"
        case setGoal = "goal_setzen"
        case sendMessage = "nachricht"
        /// Provider, account, model and effort of sessions or the coordinator in one step (ADR 0025).
        case switchRuntime = "laufzeit_wechseln"
        /// Older names, still carried out when a reply uses them; no longer offered.
        case migrateClaude = "claude_zu_codex"
        case switchAccount = "account_wechseln"
        case switchModel = "modell_wechseln"
        case resumeGoal = "goal_fortsetzen"
        /// Reopens the exact original thread; its Goal is preserved and resumed only by native continuation.
        case reopenSession = "session_fortsetzen"
        case pauseSession = "session_pausieren"
        /// Closes a tile (restorable) or ends its native goal (`/goal clear`, Codex complete; reason in `text`).
        case closeTile = "kachel_schliessen", endGoal = "ziel_beenden"
        case setAccountReserve = "account_reserve"
        case setFallbackGroup = "account_wechselgruppe"
        /// Jev's settings: on, live for which sites, which projects; only in the user's direct chat.
        case setJev = "jev_einstellen"
        case readMail = "mails_lesen"
    }

    public let kind: Kind
    /// Project name for a new session; nil means the project of the asking session.
    public var project: String?
    /// Ordered exact project names for a direct-user campaign. The Cockpit rejects unknown or duplicate names.
    public var projects: [String]?
    /// An open provider name such as "codex", "claude" or "deepseek".
    public var provider: String?
    /// First message for a new session.
    public var task: String?
    public var goal: String?
    public var worktree: Bool?
    /// A new session works for this one ("diese" = the asking session) and reports back to it.
    public var link: String?
    public var role: String?
    /// Target of a goal or message: "diese" or a session title.
    public var session: String?
    public var text: String?
    /// What a new worker is held to; a plan without a complete contract does not start.
    public var contract: DelegationContract?
    /// Reuse this identity on retries. A fresh user action creates a fresh intent.
    public var handoffID: String?
    public var workDraft: NativeInstructionWorkDraft?
    /// Declared recommendation reference; never an execution/permission claim.
    public var decisionID: UUID?
    /// Title of a new chat.
    public var title: String?
    /// A relative path below the user's canonical projects directory for `projekt_anlegen`.
    public var path: String?
    /// Allows an already existing exact directory to be registered without modifying it.
    public var registerExisting: Bool?

    public var account: String?
    public var model: String?
    public var reasoning: String?
    public var sandboxMode: String?
    public var approvalPolicy: String?
    public var accounts: [String]?
    public var reservePercent: Int?
    public var enabled: Bool?
    public var jev: DecisionSettingsChange?
    public var mail: OrchestratorMailRequest?
    /// A new session starts in its provider's native plan mode ("plan_zuerst"); false or nil: without.
    public var planFirst: Bool?
    /// The worker's effective task class (ADR 0040); free OpenCode models start only for enabled classes.
    /// Absent (and not encoded) on actions without one, so earlier contract digests stay the same.
    public var taskClass: DelegationTaskClass?
    /// `local` keeps the worker on this Mac; absent (and not encoded) so earlier digests stay the same.
    public var placement: DelegationPlacement?
    /// Set by the Cockpit only (Jev's start verdict), never decoded: YOLO may approve this routine plan.
    public var planIsRoutine = false
    /// The lead's earlier delegation this worker carries on (`continues`); its worktree may be taken over.
    /// Absent (and not encoded) on actions without one, so earlier contract digests stay the same.
    public var continues: String?
    /// TC#230: explicit lead override reason (`allow_overlap`) to start despite overlapping `owned_files`.
    /// Absent (and not encoded) on actions without one, so earlier contract digests stay the same.
    public var allowOverlap: String?
    /// Native agent mode (`"standard"`, `"plan"`, `"teamwork"`, `"goal"`; matches `NativeAgentMode.rawValue`).
    /// Absent (and not encoded) on actions without one, so earlier contract digests stay the same.
    public var agentMode: String?
    /// Whether interactive onboarding/interview prompts should be skipped (`[skip-interview]`).
    /// Absent (and not encoded) when nil.
    public var skipInterview: Bool?

    enum CodingKeys: String, CodingKey {
        case kind = "aktion", project = "projekt", projects = "projekte", provider = "anbieter", task = "auftrag", goal,
             worktree
        case link = "verknuepfen", role = "rolle", session, text, contract = "vertrag", title = "titel"
        case account, model = "modell", reasoning, accounts, reservePercent = "reserve_prozent", enabled = "aktiv"
        case sandboxMode = "sandbox", approvalPolicy = "rueckfragen"
        case mail, jev, path = "pfad", registerExisting = "bestehend_registrieren"
        case handoffID = "handoff_id", workDraft = "work_draft", decisionID = "jev_decision_id"
        case planFirst = "plan_zuerst", taskClass = "task_class", continues, placement
        case allowOverlap = "allow_overlap", agentMode = "agent_mode", skipInterview = "skip_interview"
    }

    public init(
        kind: Kind, project: String? = nil, projects: [String]? = nil, provider: String? = nil, task: String? = nil,
        goal: String? = nil,
        worktree: Bool? = nil, link: String? = nil, role: String? = nil, session: String? = nil, text: String? = nil,
        contract: DelegationContract? = nil, account: String? = nil, model: String? = nil,
        reasoning: String? = nil, accounts: [String]? = nil, reservePercent: Int? = nil, enabled: Bool? = nil,
        title: String? = nil, path: String? = nil, registerExisting: Bool? = nil,
        jev: DecisionSettingsChange? = nil,
        sandboxMode: String? = nil, approvalPolicy: String? = nil,
        handoffID: String? = nil, workDraft: NativeInstructionWorkDraft? = nil, decisionID: UUID? = nil,
        planFirst: Bool? = nil, taskClass: DelegationTaskClass? = nil, continues: String? = nil,
        placement: DelegationPlacement? = nil, allowOverlap: String? = nil,
        agentMode: String? = nil, skipInterview: Bool? = nil,
    ) {
        self.kind = kind
        self.project = project
        self.projects = projects
        self.provider = provider
        self.task = task
        self.goal = goal
        self.worktree = worktree
        self.link = link
        self.role = role
        self.session = session
        self.text = text
        self.contract = contract
        self.account = account
        self.model = model
        self.reasoning = reasoning
        self.sandboxMode = sandboxMode
        self.approvalPolicy = approvalPolicy
        self.accounts = accounts
        self.reservePercent = reservePercent
        self.enabled = enabled
        self.jev = jev
        self.title = title
        self.path = path
        self.registerExisting = registerExisting
        self.handoffID = handoffID
        self.workDraft = workDraft
        self.decisionID = decisionID
        self.planFirst = planFirst
        self.taskClass = taskClass
        self.continues = continues
        self.placement = placement
        self.allowOverlap = allowOverlap
        self.agentMode = agentMode
        self.skipInterview = skipInterview
    }

    /// Legacy chat request: `session_starten` for "Allgemein", "general" or "chat" unless a real project matches.
    public var namesChat: Bool {
        let name = project?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return kind == .startSession && ["allgemein", "general", "chat", "allgemeiner auftrag"].contains(name)
    }
}

public enum OrchestratorActions {
    static let blockStart = "```cockpit-aktionen"

    /// The action objects and when to use them, with what the Cockpit has to act on.
    static func format(inventory: String) -> String {
        """
        Aktionen sind JSON-Objekte:
        {"aktion": "session_starten", "projekt": "Name", "anbieter": "deepseek|codex|claude", \
        "auftrag": "vollständiger erster Auftrag", "goal": "prüfbare Zielbedingung oder null", \
        "handoff_id": "stabile Auftrags-ID", "plan_zuerst": false, \
        "worktree": true, "verknuepfen": "diese, Titel der Session, für die sie arbeitet, oder null", \
        "rolle": "kurzer Rollenname", "vertrag": {"abnahme": ["prüfbares Kriterium"], \
        "dateien": ["Dateien oder Ordner, die nur dieser Worker ändert"], "nicht_ziele": ["was er nicht tut"], \
        "pruefbudget": "null oder eigene Vorgabe", "stopp": "wann er aufhört und meldet"}}
        {"aktion": "chat_starten", "anbieter": "deepseek|codex|claude", "titel": "kurzer Titel", \
        "auftrag": "vollständiger erster Auftrag", "goal": "prüfbare Zielbedingung oder null", \
        "modell": "Modell-ID oder null", "reasoning": "Denkstufe oder null"}
        \(projectTaskInstructions)
        \(projectAndInputActions)
        \(OrchestratorMailRequest.instructions)
        \(OrchestratorNativeControlInstructions.text)
        \(OrchestratorCockpitRules.text)
        \(handoffInstructions)
        Handle nur, wenn der Nutzer es verlangt oder es klar zu seinem Auftrag gehört. DeepSeek eignet \
        sich für günstige Routinearbeit, Codex und Claude für Anspruchsvolles. Eine verknüpfte Session \
        arbeitet in eigenem Worktree und meldet ihr Ergebnis an ihre Ursprungssession zurück.
        \(projectTaskRules)
        Aufträge ohne Projekt und Inhalte, Marketing oder Medien über ein Produkt (Präsentationsvideo für \
        DisplayPilot, Social-Media-Seiten, Landingpage-Texte, Vergleiche über mehrere Projekte) startest du \
        mit chat_starten: ein Chat je Auftrag, jeder in eigenem Ordner außerhalb der Projekte, mehrere \
        parallel. Ein Chat liest Projekte nur; nenne das Projekt im auftrag. Er meldet Ergebnisse und \
        Zwischenstände in diesen Chat. Code im Projekt organisiert der Lead über projektgebundene \
        Sessions. Außenschritte \
        (Konto anlegen, Posten, Hochladen, Senden, Veröffentlichen) und vorhandene Logins nutzt ein Chat \
        erst, nachdem der Nutzer genau diesen Schritt in einer Frage freigegeben hat, eine Frage je \
        Schritt; dann erledigt er ihn selbst. Solche Fragen beantwortest du nie selbst, auch nicht im \
        YOLO-Modus oder mit Jev. Geheimnisse, Tokens, Schlüssel und .env-Dateien aus Projekten liest er nie.
        Jede verknüpfte session_starten braucht einen vollständigen vertrag (abnahme, dateien, nicht_ziele, stopp); \
        ohne ihn startet das Cockpit nichts. Pro Projekt schreibt standardmäßig ein Worker; weitere nur \
        in eigenem Worktree mit Dateien, die sich mit keinem laufenden Worker überschneiden. Das \
        Prüfbudget setzt das Cockpit aus dem Risiko: \(riskRule)
        \(projectCreationInstructions)
        Cockpit-Bestand:
        \(inventory.isEmpty ? "unbekannt" : inventory)
        """
    }

    private static let projectTaskInstructions = """
    {"aktion": "projekt_auftrag", "projekt": "eindeutiger Projektname", \
    "auftrag": "vollständiger Nutzerauftrag an den Projekt-Lead"}
    {"aktion": "projekt_auftrag", "projekte": ["Projekt A", "Projekt B"], \
    "auftrag": "gemeinsamer Nutzerauftrag an die Leads in dieser Reihenfolge"}
    {"aktion": "projekt_auftrag", "projekte": ["*"], \
    "auftrag": "gemeinsamer Auftrag an alle im Cockpit registrierten Projekte, einzeln in Pfadreihenfolge"}
    """

    private static let projectTaskRules = """
    Projektbezogene Aufträge des Nutzers gibst du mit projekt_auftrag an den zuständigen \
    Projekt-Lead. Auch Recherche, Analyse, Prüfung und Planung laufen dort entlang. Der Lead \
    koordiniert und startet bei Bedarf eigene Worker mit Goal und Rückgabeweg; er bearbeitet \
    Projektdateien nicht selbst. Pro direkter Nutzeranfrage nur einen projekt_auftrag ausgeben. \
    Projektweise Branch-/Worktree-Arbeit: Orchestrator plant, Leads delegieren Worker; Chats lesen nur. \
    Bei einem explizit projektweisen Nutzerauftrag nutzt du `projekte` mit den exakten Namen aus dem \
    Cockpit-Bestand. Nur wenn der Nutzer ausdrücklich alle Projekte meint, nutzt du `["*"]`; \
    dies umfasst alle registrierten Projekte und schließt den allgemeinen Chat aus. Das Cockpit hält \
    die Reihenfolge dauerhaft fest und sendet erst nach belegter \
    Lead-Rückgabe den nächsten Auftrag. Eine bloß informative Agentennotiz ist kein Nutzerauftrag. \
    Leads schlafen zwischen Ereignissen. Status- und Infofragen zu einem Projekt beantwortest du aus dem \
    Cockpit-Bestand (Lead-Status, offene Delegationen, Sessions) ohne Nachricht an den Lead; ihn erreicht \
    nur ein Auftrag oder eine nötige Entscheidung, und jede solche Nachricht weckt ihn. \
    session_starten verwendest du \
    für Projekte nur, wenn der Nutzer ausdrücklich eine eigene neue Session verlangt.
    """

    private static let projectAndInputActions = """
    {"aktion": "projekt_anlegen", "pfad": "Apps/Apple/macOS/NeuesProjekt", \
    "bestehend_registrieren": false}
    {"aktion": "goal_setzen", "session": "diese oder Kachel-ID", "goal": "Zielbedingung"}
    {"aktion": "nachricht", "session": "diese oder Kachel-ID", "text": "Nachricht"}
    """

    static let riskRule = "Auth, Migrationen, Zahlungen, Deploys und Irreversibles heben die Prüfung an, "
        + "sonst gilt die günstigste verlässliche Prüfung; höchstens \(CheckDepth.maximumReviewRounds) Review-Runden "
        + "je abgegrenztem Implementierungspaket, nicht über die gesamte Session oder das Goal. "
        + "Weitere Runden nur nach materieller Korrektur oder bei offenem Befund."

    private static let handoffInstructions = """
    Neue Projektworker brauchen handoff_id: pro neuem Auftrag einmal eine neue ID, bei Retry dieselbe \
    ID und denselben Vertrag. Bei unknown nur den bestehenden Beleg abgleichen; keine neue ID oder \
    Ersatzsession. Start, native Eingabe, eigenes Goal und fachliche Abnahme sind getrennte Belege.
    Das neue eigene Goal kommt einmal im Initialbrief; nach session_starten kein paralleles goal_setzen.
    \(planFirstRule)
    """

    static func blockInstructions(inventory: String) -> String {
        """
        Du kannst im Cockpit selbst handeln: hänge an reply einen Block \(blockStart) mit einer JSON-Liste \
        von Aktionen an und schließe ihn mit ```.
        \(format(inventory: inventory))
        """
    }

    static func sessionStartInstructions(inventory: String) -> String {
        """
        Einen Projektauftrag gibst du dem zuständigen Projekt-Lead; er startet und überwacht seine Worker. \
        Hänge an reply einen Block \(blockStart) mit genau einer Aktion an und schließe ihn mit ```:
        [{"aktion": "projekt_auftrag", "projekt": "eindeutiger Projektname", \
        "auftrag": "vollständiger Auftrag an den Projekt-Lead"}]
        Nur wenn der Nutzer ausdrücklich eine eigene neue Session verlangt, darfst du stattdessen \
        session_starten verwenden:
        [{"aktion": "session_starten", "projekt": "Name", "anbieter": "deepseek|codex|claude|opencode", \
        "account": "fest gebundene Account-ID, falls vorgegeben", "modell": "konkrete verfügbare Modell-ID", \
        "reasoning": "für dieses Modell verfügbare Denkstufe", "auftrag": "vollständiger erster Auftrag", \
        "goal": null, "worktree": true}]
        modell und reasoning sind Pflichtfelder: anhand der aktuellen Anbieter-/Accountmodelle wählen; \
        keine Defaults erfinden, feste Projekt-/Anbieter-/Accountbindung erhalten. Keine anderen Aktionen. \
        Fehlen Projekt oder Auftrag, frag nach. Behaupte keinen gestarteten Lead/Worker vor der Cockpitannahme.
        Cockpit-Bestand:
        \(inventory.isEmpty ? "unbekannt" : inventory)
        """
    }

    static func isSpokenSessionStart(_ action: OrchestratorAction) -> Bool {
        action.kind == .projectTask || action.kind == .startSession && action.link == nil
    }
}
