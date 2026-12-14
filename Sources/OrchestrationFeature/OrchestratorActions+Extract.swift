import Foundation

public extension OrchestratorActions {
    /// Splits a reply into its text and its action block.
    static func extract(from reply: String) -> (text: String, actions: [OrchestratorAction]) {
        guard let start = reply.range(of: blockStart) else {
            return (reply.trimmingCharacters(in: .whitespacesAndNewlines), [])
        }
        let rest = reply[start.upperBound...]
        let end = rest.range(of: "```")
        let json = end.map { rest[..<$0.lowerBound] } ?? rest
        let actions = (try? JSONDecoder().decode([OrchestratorAction].self, from: Data(json.utf8))) ?? []
        let text = String(reply[..<start.lowerBound]) + (end.map { String(rest[$0.upperBound...]) } ?? "")
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), actions)
    }
}

public extension OrchestratorActions {
    /// A one-shot start assessment has no chat that explains the reply format. Left to the assessor,
    /// while the managed path read only `{"aktionen"}` and the others only the block, every
    /// provider-free managed delegation ended as "no unique new session start" (0a4822fe, 46af4767, 13.10.).
    static let oneShotStartFormat = "\nAntwortformat: Schreibe in reply kurz Auswahlgrund und Ausweichoption "
        + "und hänge danach einen Block \(blockStart) mit einer JSON-Liste mit genau einer session_starten-Aktion "
        + "ohne verknuepfen und session an; schließe ihn mit ```."

    /// The proposed start of a one-shot assessment: the action block, else the session-request
    /// object (`{"antwort", "aktionen"}`), a bare action list or a single action object.
    static func proposedSessionStart(from reply: String) -> (text: String, actions: [OrchestratorAction]) {
        let block = extract(from: reply)
        guard block.actions.isEmpty else { return block }
        let result = OrchestrationController.sessionRequestResult(from: reply)
        guard result.actions.isEmpty else { return (result.answer, result.actions) }
        let decoder = JSONDecoder()
        if let start = reply.firstIndex(of: "["), let end = reply.lastIndex(of: "]"), start < end,
           let list = try? decoder.decode([OrchestratorAction].self, from: Data(reply[start ... end].utf8)) {
            return (block.text, list)
        }
        if let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
           let single = try? decoder.decode(OrchestratorAction.self, from: Data(reply[start ... end].utf8)) {
            return (block.text, [single])
        }
        return block
    }
}
