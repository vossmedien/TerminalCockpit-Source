import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature

/// "Aufgabenlisten der Sessions" (`SessionTaskList`): Codex gets its plan tool and sentence from the
/// session launch; Claude's switch and native teamwork agent-teams environment are applied here.
enum SessionChecklistSetting {
    static let key = SessionTaskList.key
    static let agentTeamsVariable = "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS"
    static let agentTeamsInstruction =
        "Teamwork-Modus aktiv: Nutze native Claude-Agent-Teams für parallele Teilaufgaben, wenn sinnvoll."

    static var isOn: Bool {
        SessionTaskList.isOn
    }

    /// Claude's own switch for its task tools, and experimental Agent Teams when the tile mode is `.teamwork`.
    static func apply(to request: inout ClaudeSessionLaunchRequest, defaults: UserDefaults = .cockpit) {
        if isOn {
            request.extraEnvironment[ClaudeTaskList.enableVariable] = "true"
            request.addSystemInstruction(ClaudeTaskList.instruction)
        }
        let tileID = request.extraEnvironment[ClaudeUsageBridge.tileVariable]
            .flatMap(UUID.init(uuidString:))
            .map(SessionID.init(rawValue:))
        if CockpitSessionAgentModes.storedMode(for: tileID, defaults: defaults) == .teamwork {
            request.extraEnvironment[agentTeamsVariable] = "1"
            request.addSystemInstruction(agentTeamsInstruction)
        }
    }
}
