import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// An answer to a selection open in one tile (AskUserQuestion, a choice list), asked for by an
/// authorized caller. The app chooses the option through the same path as an answer from the
/// iPhone: only while the tile still offers exactly that option on its screen.
public struct SessionDialogAnswerRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let session: String
    /// The 1-based option number as the dialog shows it; with `options`, their first.
    public let option: Int
    /// One option number per open question of a dialog of several, in order (TC#207); nil: `option` alone.
    public let options: [Int]?
    /// The open dialog's identity as a receipt's `dialog.id` named it. The app chooses nothing when it
    /// is missing or the tile now shows another question, page or session binding.
    public let dialog: String?
    public let createdAt: Date
    /// Where the request came from (`ControlOrigin`), always named; old files without it: `.legacy`, ORIGIN_MISSING.
    public let origin: ControlOrigin

    public init(
        id: String = UUID().uuidString.lowercased(), session: String, option: Int, dialog: String? = nil,
        options: [Int]? = nil, createdAt: Date = Date(), origin: ControlOrigin,
    ) {
        self.origin = origin
        self.id = id
        self.session = session
        self.option = option
        self.options = options
        self.dialog = dialog
        self.createdAt = createdAt
    }

    /// Two to ten options, each a number a dialog shows.
    public static func validList(_ options: [Int]) -> Bool {
        (2 ... 10).contains(options.count) && options.allSatisfy { (1 ... 99).contains($0) }
    }
}

/// Lifts a project's stop gate, asked for by an external agent the user allowed to steer sessions.
/// Like the UI's "Fortsetzen" on a project it starts nothing; stopped tiles stay stopped.
public struct ProjectStopReleaseRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    /// The project's ID or its absolute folder.
    public let project: String
    /// The declared external agent, kept for the audit line.
    public let agent: String
    public let createdAt: Date

    public init(id: String = UUID().uuidString.lowercased(), project: String, agent: String, createdAt: Date = Date()) {
        self.id = id
        self.project = project
        self.agent = agent
        self.createdAt = createdAt
    }
}

public extension DelegationInbox {
    static let dialogAnswerPrefix = "session-answer-request-"
    static let projectStopReleasePrefix = "project-stop-release-request-"

    func submit(_ request: SessionDialogAnswerRequest) throws {
        guard request.option > 0, request.option <= 99, (request.dialog?.utf8.count ?? 0) <= 200,
              request.options.map(SessionDialogAnswerRequest.validList) ?? true,
              request.options.map({ $0.first == request.option }) ?? true
        else { throw RuntimeControlInboxError.invalid }
        try submitRuntimeControl(request, id: request.id, prefix: Self.dialogAnswerPrefix)
    }

    func pendingDialogAnswerRequests() -> [SessionDialogAnswerRequest] {
        pendingRuntimeControls(prefix: Self.dialogAnswerPrefix).sorted { $0.createdAt < $1.createdAt }
    }

    func claimDialogAnswerRequest(_ request: SessionDialogAnswerRequest) throws -> Bool {
        try claimRuntimeControl(request, id: request.id, prefix: Self.dialogAnswerPrefix)
    }

    func isDialogAnswerWaiting(_ requestID: String) -> Bool {
        runtimeControlWaiting(requestID, prefix: Self.dialogAnswerPrefix)
    }

    func submit(_ request: ProjectStopReleaseRequest) throws {
        guard ExternalDelegationReceipt.isValidAgentID(request.agent) else { throw RuntimeControlInboxError.invalid }
        try submitRuntimeControl(request, id: request.id, prefix: Self.projectStopReleasePrefix)
    }

    func pendingProjectStopReleaseRequests() -> [ProjectStopReleaseRequest] {
        pendingRuntimeControls(prefix: Self.projectStopReleasePrefix).sorted { $0.createdAt < $1.createdAt }
    }

    func claimProjectStopReleaseRequest(_ request: ProjectStopReleaseRequest) throws -> Bool {
        try claimRuntimeControl(request, id: request.id, prefix: Self.projectStopReleasePrefix)
    }

    func isProjectStopReleaseWaiting(_ requestID: String) -> Bool {
        runtimeControlWaiting(requestID, prefix: Self.projectStopReleasePrefix)
    }
}

public extension SessionControlRefusal {
    var errorDescription: String? {
        switch self {
        case .cockpitNotRunning:
            SessionInsightQuery.notRunningCode + "Das Cockpit läuft nicht oder antwortet nicht; nichts gespeichert."
        case let .cockpitUnresponsive(pid, age):
            SessionInsightQuery.unresponsiveMessage(pid: pid, age: age)
        case .invalidAgent:
            "Das Feld „external_agent_id“ ist ungültig."
        case .managedCaller:
            "MANAGED_CALLER: Eine Cockpit-Session steuert ohne external_agent_id nur sich selbst."
        case .externalNotAllowed:
            "EXTERNAL_CONTROL_OFF: Externe Agenten dürfen Sessions steuern und Projekte anlegen nur, wenn der "
                + "Nutzer in den Cockpit-Einstellungen „Externe Agenten dürfen Sessions steuern“ einschaltet; "
                + "nichts gespeichert."
        case .controlTokenRequired:
            "CONTROL_TOKEN_REQUIRED: Externe Steuerung braucht das in den Cockpit-Einstellungen erzeugte "
                + "Token (Umgebung COCKPIT_CONTROL_TOKEN oder Feld control_token); nichts gespeichert."
        case .unboundCaller:
            "Das Feld „source“ ist ungültig."
        case .foreignTarget:
            "FOREIGN_TARGET: Eine Cockpit-Session steuert über MCP nur sich selbst und die Laufzeit ihrer "
                + "eigenen verlinkten Worker; nichts geändert."
        case .forgedCapability:
            "Der Sitzungsnachweis ist ungültig."
        case let .ambiguousOwner(reason):
            "AMBIGUOUS_OWNER: \(reason) Keine Aktion; bitte die eigene Kachel-ID nennen."
        case .originMissing:
            "ORIGIN_MISSING: Die Steueranfrage nennt keine Herkunft (altes Format) und gilt nie als Operator; "
                + "nichts ausgeführt."
        case .permissionAnswerForbidden:
            Self.permissionAnswerForbiddenCode + ": Den Berechtigungsdialog einer Kachel beantworten nur der "
                + "Projektlead ihres Projekts, der Orchestrator und ein externer Agent bei eingeschalteter Freigabe "
                + "„Externe Agenten dürfen Sessions steuern“; nichts gewählt."
        }
    }
}
