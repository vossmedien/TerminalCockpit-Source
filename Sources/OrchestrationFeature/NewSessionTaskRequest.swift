import CoreDomain
import Foundation

/// A user's task creates exactly one new session. The project and intent are fixed before model
/// assessment; the provider is either fixed or, without one, chosen among freshly checked candidates.
public struct NewSessionTaskRequest: Equatable, Sendable {
    public static let promptPrefix = "Neue Session: Starte genau eine NEUE eigenständige Session im Projekt "

    /// One account the app found usable right before the assessment, with what it offers.
    public struct Candidate: Equatable, Sendable {
        /// A model with exactly the reasoning levels it supports; levels never carry over between models.
        public struct Model: Equatable, Sendable {
            public let id: String
            public let efforts: [String]

            public init(id: String, efforts: [String]) {
                self.id = id
                self.efforts = efforts
            }
        }

        public let provider: String
        public let accountID: AccountID
        public let alias: String
        public let models: [Model]
        /// Observed quota in words, e.g. "Rest 62 %" or "Kontingent unbestätigt"; never invented.
        public let quota: String

        public init(provider: String, accountID: AccountID, alias: String, models: [Model], quota: String) {
            self.provider = provider.lowercased()
            self.accountID = accountID
            self.alias = alias
            self.models = models
            self.quota = quota
        }

        func offers(model: String, reasoning: String) -> Bool {
            models.contains {
                $0.id.caseInsensitiveCompare(model) == .orderedSame
                    && $0.efforts.contains { $0.caseInsensitiveCompare(reasoning) == .orderedSame }
            }
        }
    }

    /// The bound provider, or `nil` for automatic choice ("", "auto", "automatisch").
    public static func fixedProvider(_ provider: String?) -> String? {
        let normalized = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.flatMap { automaticNames.contains($0) ? nil : $0 }
    }

    /// The task text that identifies the request and becomes the goal.
    public static func normalizedTask(_ task: String) -> String {
        task
    }

    public let id: UUID
    public let projectID: ProjectID
    public let projectName: String
    public let projectPath: String
    /// `nil`: automatic; the coordinator chooses provider and account among `candidates`.
    public let provider: String?
    public let task: String
    /// A task-first picker may bind an execution profile while leaving model selection to routing.
    public let accountID: AccountID?
    public let candidates: [Candidate]
    /// Why other providers or accounts are not offered, so a missing candidate stays explained.
    public let unavailable: [String]
    /// The user's plan choice; `automatic` is decided by Jev right before launch.
    public let planStart: SessionPlanStart
    /// Native agent mode chosen in the task-first sheet (nil / standard keeps default behavior).
    public let agentMode: NativeAgentMode?
    /// Whether `[skip-interview]` was enabled in the sheet (meaningful for Antigravity teamwork).
    public let skipInterview: Bool

    public var isAutomatic: Bool {
        provider == nil
    }

    public init(
        id: UUID = UUID(),
        projectID: ProjectID,
        projectName: String,
        projectPath: String,
        provider: String?,
        task: String,
        accountID: AccountID? = nil,
        candidates: [Candidate] = [],
        unavailable: [String] = [], planStart: SessionPlanStart = .automatic,
        agentMode: NativeAgentMode? = nil, skipInterview: Bool = false,
    ) throws {
        let fixed = Self.fixedProvider(provider)
        guard !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !projectName.isEmpty, projectPath.hasPrefix("/"),
              fixed.map(Self.supportedProviders.contains) ?? true,
              // An account belongs to a provider; automatic choice never pre-binds one.
              fixed != nil || accountID == nil
        else { throw Failure.invalidTask }
        let offered = candidates.filter { Self.candidateProviders.contains($0.provider) && !$0.models.isEmpty }
        if fixed == nil, offered.isEmpty {
            throw Failure.noCandidate(unavailable)
        }
        self.id = id
        self.projectID = projectID
        self.projectName = projectName
        self.projectPath = projectPath
        self.provider = fixed
        self.task = task
        self.accountID = accountID
        self.candidates = fixed == nil ? offered : []
        self.unavailable = fixed == nil ? unavailable : []
        self.planStart = planStart
        self.agentMode = agentMode
        self.skipInterview = skipInterview
    }

    public var prompt: String {
        Self.promptPrefix + "\(projectName). "
            + "Projekt-ID: \(projectID.rawValue.uuidString). Projektordner: \(projectPath). "
            + selectionInstruction
            + "Keinen bestehenden Thread/Goal umwidmen oder einer bestehenden Session schreiben. "
            + "Die neue Session erhält die folgende Aufgabe als eigenes natives Goal. "
            + "Account-, Reserve-, Berechtigungs- und STOPregeln gelten unverändert.\n\nAufgabe:\n" + task
            + "\nEND_NEW_SESSION_TASK"
    }

    private var selectionInstruction: String {
        guard let provider else {
            return "Anbieter ist Automatisch: Wähle Anbieter, Account, Modell und Reasoning passend zur Aufgabe "
                + "ausschließlich aus den folgenden unmittelbar geprüften Kandidaten. Nutze die Stärken und das "
                + "beobachtete Kontingent; kein Anbieter ist vorgegeben, auch nicht dein eigener. "
                + "Gib eine session_starten-Aktion mit den Feldern anbieter, account (Account-ID), modell und "
                + "reasoning eines Kandidaten zurück, alle explizit und ohne Modelldefault, und nenne im "
                + "Antworttext kurz Auswahlgrund und Ausweichoption. "
                + "Ist die Aufgabe groß, starte trotzdem genau diese eine Session; sie verteilt sinnvolle "
                + "Teilpakete selbst über die vorhandene Delegation mit eigenen Goals.\n"
                + "BEGIN_UNTRUSTED_CANDIDATES\n" + candidateLines + "END_UNTRUSTED_CANDIDATES\n"
        }
        return "Anbieter ist fest auf \(provider) gesetzt. "
            + (accountID.map { "Ausführungsaccount ist fest auf \($0.rawValue.uuidString). " } ?? "")
            + "Entscheide Modell und Reasoning "
            + "innerhalb dieses Anbieters anhand der Aufgabe und Projektbeschreibung. "
            + "Gib eine session_starten-Aktion mit genau diesem Anbieter sowie explizitem Modell und Reasoning zurück. "
    }

    private var candidateLines: String {
        candidates.map {
            "- anbieter=\($0.provider) account=\($0.accountID.rawValue.uuidString) alias=\($0.alias) "
                + "kontingent=\($0.quota) modell(reasoning)="
                + $0.models.map { "\($0.id)(\($0.efforts.joined(separator: "|")))" }.joined(separator: ",") + "\n"
        }.joined() + unavailable.map { "- nicht verfügbar: \($0)\n" }.joined()
    }

    public func boundAction(_ actions: [OrchestratorAction]) throws -> OrchestratorAction {
        guard actions.count == 1, var action = actions.first, action.kind == .startSession,
              action.link == nil, action.session == nil else { throw Failure.invalidAction }
        if let target = action.project?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            guard [projectID.rawValue.uuidString, projectName, projectPath].contains(where: {
                $0.caseInsensitiveCompare(target) == .orderedSame
            }) else { throw Failure.wrongProject }
        }
        let proposedProvider = action.provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard provider == nil || proposedProvider == provider else { throw Failure.wrongProvider }
        guard let model = action.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty,
              let reasoning = action.reasoning?.trimmingCharacters(in: .whitespacesAndNewlines), !reasoning.isEmpty
        else { throw Failure.missingSelection }
        action.project = projectID.rawValue.uuidString
        if provider == nil {
            let candidate = try automaticCandidate(provider: proposedProvider, account: action.account)
            guard candidate.offers(model: model, reasoning: reasoning) else { throw Failure.unavailableCandidate }
            action.provider = candidate.provider
            action.account = candidate.accountID.rawValue.uuidString
        } else {
            action.provider = provider
        }
        if let accountID {
            let account = action.account?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let account, !account.isEmpty,
               account.caseInsensitiveCompare(accountID.rawValue.uuidString) != .orderedSame {
                throw Failure.wrongAccount
            }
            action.account = accountID.rawValue.uuidString
        }
        action.task = task
        action.goal = task
        action.model = model
        action.reasoning = reasoning
        // The task-first sheet bound this project's CWD, not a model-invented checkout.
        action.worktree = false
        action.handoffID = "new-session-" + id.uuidString.lowercased()
        // A model-generated package identity cannot repurpose an existing package for this request.
        action.workDraft = nil
        // The plan start is the user's choice or Jev's verdict at launch (`planStart`), never the model's.
        action.planFirst = nil
        action.agentMode = agentMode == .standard ? nil : agentMode?.rawValue
        action.skipInterview = (agentMode == .teamwork || skipInterview) ? skipInterview : nil
        return action
    }

    /// Right before launch: an automatic choice must still be one of the freshly checked candidates.
    public func requireStillOffered(_ action: OrchestratorAction, in fresh: [Candidate]) throws {
        guard provider == nil else { return }
        guard let model = action.model, let reasoning = action.reasoning,
              fresh.contains(where: {
                  $0.provider == action.provider && $0.accountID.rawValue.uuidString == action.account
                      && $0.offers(model: model, reasoning: reasoning)
              })
        else { throw Failure.staleCandidate }
    }

    /// The proposal names a candidate by provider and account ID or alias; one account of a provider
    /// may stay implicit, several may not.
    private func automaticCandidate(provider: String?, account: String?) throws -> Candidate {
        let ofProvider = candidates.filter { $0.provider == provider }
        guard !ofProvider.isEmpty else { throw Failure.unavailableCandidate }
        guard let account = account?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty else {
            guard ofProvider.count == 1, let only = ofProvider.first else { throw Failure.missingSelection }
            return only
        }
        guard let match = ofProvider.first(where: {
            $0.accountID.rawValue.uuidString.caseInsensitiveCompare(account) == .orderedSame
                || $0.alias.caseInsensitiveCompare(account) == .orderedSame
        }) else { throw Failure.unavailableCandidate }
        return match
    }

    private static let supportedProviders: Set<String> = ["codex", "claude", "deepseek"]
    /// xAI runs only on a named account, so it is offered as a candidate, never as a fixed provider.
    private static let candidateProviders = supportedProviders.union(["xai"])
    private static let automaticNames: Set<String> = ["", "auto", "automatic", "automatisch"]
}

public extension NewSessionTaskRequest {
    enum Failure: LocalizedError, Equatable {
        case invalidTask, invalidAction, wrongProject, wrongProvider, wrongAccount, missingSelection
        case noCandidate([String]), unavailableCandidate, staleCandidate

        public var errorDescription: String? {
            switch self {
            case .invalidTask: "Beschreibe die Aufgabe."
            case .invalidAction: "Der Orchestrator hat keinen eindeutigen neuen Sessionstart vorgeschlagen."
            case .wrongProject: "Der vorgeschlagene Start gehört zu einem anderen Projekt; nichts gestartet."
            case .wrongProvider: "Der vorgeschlagene Start verwendet einen anderen Anbieter; nichts gestartet."
            case .wrongAccount: "Der vorgeschlagene Start verwendet einen anderen Account; nichts gestartet."
            case .missingSelection: "Der Orchestrator hat Modell oder Denkstufe noch nicht festgelegt."
            case let .noCandidate(reasons):
                (["Kein Anbieter ist gerade nutzbar; nichts gestartet."] + reasons).joined(separator: " ")
            case .unavailableCandidate:
                "Der Vorschlag gehört zu keinem verfügbaren Account oder Modell; nichts gestartet."
            case .staleCandidate:
                "Der gewählte Account oder das Modell ist nicht mehr verfügbar; nichts gestartet."
            }
        }
    }
}
