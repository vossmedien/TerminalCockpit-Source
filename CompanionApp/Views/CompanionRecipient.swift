import CompanionAPI
import SwiftUI

/// Who the next message goes to. The name always stands next to the colour: six hues cannot tell
/// every project apart.
enum CompanionRecipient: Hashable, Codable, Identifiable {
    case orchestrator
    case lead(UUID)

    var id: String {
        switch self {
        case .orchestrator: "orchestrator"
        case let .lead(projectID): projectID.uuidString
        }
    }
}

/// The way to a recipient at this moment. `blocked` names why, so nothing fails without a word.
enum RecipientRoute: Equatable {
    case orchestrator
    case lead(CompanionSessionBinding)
    case firstRequest(CompanionProjectChatRequest)
    case blocked(String)

    var target: CompanionSessionBinding? {
        if case let .lead(binding) = self {
            binding
        } else {
            nil
        }
    }

    var projectRequest: CompanionProjectChatRequest? {
        if case let .firstRequest(request) = self {
            request
        } else {
            nil
        }
    }

    var blockedReason: String? {
        if case let .blocked(reason) = self {
            reason
        } else {
            nil
        }
    }
}

extension CompanionSync {
    func project(for recipient: CompanionRecipient) -> CompanionProjectCoordinationSnapshot? {
        guard case let .lead(id) = recipient else { return nil }
        return orchestrator?.projects?.first { $0.id == id }
    }

    /// Names a recipient that is gone instead of quietly switching to another one.
    func name(of recipient: CompanionRecipient) -> String {
        switch recipient {
        case .orchestrator: String(localized: "Orchestrator")
        case .lead: project(for: recipient)?.title ?? String(localized: "Projekt nicht verfügbar")
        }
    }

    func fill(of recipient: CompanionRecipient) -> Color {
        switch recipient {
        case .orchestrator: Theme.paper
        case .lead: project(for: recipient).map { Theme.hue(for: $0.title) } ?? Theme.trackOff
        }
    }

    func onFill(of recipient: CompanionRecipient) -> Color {
        switch recipient {
        case .orchestrator: Theme.onPaper
        case .lead: project(for: recipient) == nil ? Theme.paper : Theme.onColor
        }
    }

    /// Who is asked, in the words of the field and the sheet.
    func placeholder(for recipient: CompanionRecipient) -> String {
        switch recipient {
        case .orchestrator: String(localized: "An den Orchestrator …")
        case .lead: String(localized: "An den Lead von \(name(of: recipient)) …")
        }
    }

    var canSteer: Bool {
        heartbeat.map { !$0.isStale() && $0.accessLevel >= .steer } == true
    }

    func route(to recipient: CompanionRecipient, now: Date = Date()) -> RecipientRoute {
        guard case .lead = recipient else {
            return orchestrator?.isEnabled == true
                ? .orchestrator : .blocked(String(localized: "Die Orchestrierung ist auf dem Mac aus."))
        }
        guard let project = project(for: recipient) else {
            return .blocked(String(localized: "Dieses Projekt meldet der Mac gerade nicht."))
        }
        guard let heartbeat, !heartbeat.isStale(now: now) else {
            return .blocked(String(localized: "Mac-Status nicht aktuell. Nichts gesendet, dein Text bleibt stehen."))
        }
        guard heartbeat.accessLevel >= .steer else {
            return .blocked(String(localized: "Am Mac fehlt der Zugriff „Steuern“."))
        }
        if let target = project.chatTarget(now: now) {
            return .lead(target)
        }
        if let request = project.chatRequest(now: now) {
            return .firstRequest(request)
        }
        return .blocked(leadStatus(of: project, now: now))
    }

    /// One sentence for the head of a project and for a message that cannot go out.
    func leadStatus(of project: CompanionProjectCoordinationSnapshot, now: Date = Date()) -> String {
        guard let assignment = project.assignment else {
            return project.chatTarget(now: now) == nil
                ? String(localized: "Nicht erreichbar oder Bindung veraltet") : String(localized: "Lead erreichbar")
        }
        guard assignment.isCurrent(now: now) else {
            return String(localized: "Projektzustand veraltet – zuerst aktualisieren")
        }
        switch assignment.state {
        case "dormant":
            return project.takesLeadMessages
                ? project.waitReason ?? String(localized: "Lead bereit")
                : String(localized: "Projektkoordinator wird beim ersten Senden eingerichtet")
        case "provisioning": return String(localized: "Einrichtung läuft – ursprünglichen Auftrag am Mac prüfen")
        case "stopped": return String(localized: "Projektbereich gestoppt – zuerst am Mac fortsetzen")
        case "paused": return String(localized: "Projektkoordinator pausiert")
        case "bound":
            return project.chatTarget(now: now) == nil
                ? String(localized: "Nicht erreichbar oder Bindung veraltet") : String(localized: "Lead erreichbar")
        default: return String(localized: "Projektzustand unklar – keine erneute Einrichtung")
        }
    }
}

enum RecipientSendOutcome: Equatable {
    case sent(UUID)
    case refused(String)
}

extension CompanionCommands {
    /// The field never decides on its own whether a message may go. A stale view of the Mac is
    /// renewed once on the tap; a route that stays closed says why and the words stay in the field.
    func send(_ text: String, image: Data?, to recipient: CompanionRecipient) async -> RecipientSendOutcome {
        var route = sync.route(to: recipient)
        if route.blockedReason != nil {
            await sync.refresh()
            route = sync.route(to: recipient)
        }
        if let reason = route.blockedReason {
            return .refused(reason)
        }
        recordDeliveryFailure(nil)
        guard let id = sendChat(text, image: image, target: route.target, projectRequest: route.projectRequest) else {
            return .refused(sendError ?? chatCacheError ??
                String(localized: "Nicht gesendet, dein Text bleibt stehen."))
        }
        return .sent(id)
    }
}
