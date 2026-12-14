import Foundation

/// "Aufgabenlisten der Sessions": every CLI keeps its own task list, which the Cockpit shows. One switch
/// for all providers (ADR 0025); each provider's adapter turns it on its own way.
public enum SessionTaskList {
    public static let key = "cockpit.sessions.task-lists"

    /// On by default; it takes effect when a tile starts.
    public static var isOn: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    /// Codex 0.162.1 offers its `update_plan` tool only with this override: without it a probe
    /// session found no such tool, with it the call succeeded (probed 12.10.2026). The tool itself
    /// is harmless; whether a session is asked to keep a plan follows the switch.
    public static let codexToolArguments = ["-c", "tools.update_plan.enabled=true"]

    /// Codex keeps no plan unasked; this sentence makes it do so.
    public static let codexInstruction = """
    Führe bei Aufträgen mit mehreren Schritten deinen Plan mit dem Werkzeug update_plan (im Code-Modus \
    tools.update_plan): lege die Schritte zu Beginn an, halte genau einen Schritt in_progress und setze \
    erledigte Schritte sofort auf completed. Das Cockpit zeigt den Plan als Aufgabenliste.
    """

    /// The developer instructions of a new Codex thread: the user's standing instruction and, with the
    /// switch on, the plan sentence.
    public static func codexInstructions(standing: String, keepsTaskList: Bool = isOn) -> String {
        guard keepsTaskList else { return standing }
        return standing.isEmpty ? codexInstruction : standing + "\n\n" + codexInstruction
    }
}
