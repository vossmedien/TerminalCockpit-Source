import AppKit

@MainActor
enum ClaudeAPISession {
    /// Confirm the billing identity for every new session, even when the picker remembered it.
    static func confirm(account: ClaudeAccount, model: String, directory: URL, workspaceID: String?) -> Bool {
        let alert = NSAlert()
        let workspace = workspaceID ?? String(localized: "Standard (keine Workspace-ID)", bundle: .main)
        alert.messageText = String(localized: "Claude-API-Session starten?", bundle: .main)
        alert.informativeText = String(
            localized: """
            Konto: \(account.alias)
            Workspace: \(workspace)
            Modell: \(model)
            Projekt: \(directory.path)

            API-Abrechnung. Guthaben und tatsächliche Abrechnung werden in der Claude Console geführt.
            """,
            bundle: .main,
        )
        alert.addButton(withTitle: String(localized: "Mit diesem API-Konto starten", bundle: .main))
        alert.addButton(withTitle: String(localized: "Abbrechen", bundle: .main))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
