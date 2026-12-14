import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

/// Chats that belong to no project (ADR 0026): ordinary tiles in one hidden container project whose
/// folder is the app's own `Chats` folder, each chat with a folder of its own and the rules below.
/// The folder work runs in `ChatStore` off the main actor; this side registers, names and decides.
@MainActor
enum CockpitChats {
    /// Keys of the replaced "Allgemein" workspace; removed on every start, which does nothing twice.
    static let legacyKeys = ["cockpit.general-workspace.path", "cockpit.general-workspace.project"]
    static let containerName = "Chats"
    /// Windows that start together share one registration, so the container is added once.
    static var registration: Task<Void, Never>?

    static var outwardStepRefusal: String {
        String(
            localized: "Konten, Posten, Hochladen, Senden und Veröffentlichen gibt in einem Chat nur der Nutzer frei.",
            bundle: .main,
        )
    }

    static var notReady: NativeControlError {
        NativeControlError(String(localized: "Der Chat-Ordner ist noch nicht bereit.", bundle: .main))
    }

    static func removeLegacyKeys(_ defaults: UserDefaults = .cockpit) {
        for key in legacyKeys {
            defaults.removeObject(forKey: key)
        }
    }

    /// The ID a chat reports under; its reports reach the orchestrator's chat.
    static func reportID(_ shortID: String) -> String {
        "chat-\(shortID)"
    }

    static func defaultTitle() -> String {
        String(localized: "Neuer Chat", bundle: .main)
    }

    /// The title of a chat the coordinator starts: its own, else its role, else the first words.
    static func title(for action: OrchestratorAction) -> String {
        let candidates = [action.title, action.role, action.task.map { String($0.prefix(48)) }]
        let named = candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        return named.first { !$0.isEmpty } ?? defaultTitle()
    }

    /// A chat is a tile of the container that is no linked helper of another tile.
    static func isChat(_ session: WorkspaceSession, container: ProjectID?, isHelper: Bool) -> Bool {
        session.projectID == container && !isHelper
    }

    /// The chat a new worker belongs to when no project is named: only the one it is linked to. An
    /// unlinked one never shares a chat's folder, rules and report ID; it is a chat of its own.
    static func home(
        for action: OrchestratorAction, parent: WorkspaceSession?, inChats: (WorkspaceSession) -> Bool,
    ) -> WorkspaceSession? {
        guard names(nothing: action.project), let parent, inChats(parent) else { return nil }
        return parent
    }

    /// `session_starten` from a chat with neither a project nor a link: a new chat, not a second
    /// session in the asking chat's folder.
    static func startsChat(fromChat action: OrchestratorAction, originIsChat: Bool) -> Bool {
        originIsChat && action.kind == .startSession && names(nothing: action.project) && names(nothing: action.link)
    }

    private static func names(nothing text: String?) -> Bool {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A goal or message the coordinator types into a chat on a session's behalf, not the user's,
    /// that asks for a step outside: the user approves such a step in the chat itself.
    static func refusesOutwardStep(
        _ action: OrchestratorAction, userDirected: Bool, fromSession: Bool, intoChat: Bool,
    ) -> Bool {
        let text = [action.text, action.goal].compactMap(\.self).joined(separator: "\n")
        return refusesOutwardStep(text, userDirected: userDirected, fromSession: fromSession, intoChat: intoChat)
    }

    static func refusesOutwardStep(_ text: String, userDirected: Bool, fromSession: Bool, intoChat: Bool) -> Bool {
        guard !userDirected, fromSession, intoChat else { return false }
        return OrchestrationProtectedGround.concerns(text, publishingStrictly: true)
    }

    /// Whether another tile still works in `folder` or below it; then the folder never goes to the Trash.
    static func folderInUse(_ folder: String, byOthers paths: [String]) -> Bool {
        let root = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.path
        return paths.contains { path in
            let other = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
            return other == root || other.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    /// Who asks, as questions, notifications and the iPhone name it: a chat by its own title.
    static func askerLabel(_ title: String) -> String {
        String(localized: "Chat „\(title)“", bundle: .main)
    }

    /// The rules every chat folder carries, for every CLI; `reportID` names the chat's report ID.
    static func rules(reportID: String?) -> String {
        let report = reportID.map {
            "- Melde als dieser Chat Ergebnisse und wichtige Zwischenstände mit dem Werkzeug cockpit_report und "
                + "der delegation_id \"\($0)\"; path ist dieser Ordner oder die Datei. So erreichen sie den "
                + "Orchestrator. Diese ID gehört nur dem Chat selbst: Wer hier mit eigenem Auftrag und eigener "
                + "delegation_id arbeitet, meldet nur mit der ID aus seinem Auftrag."
        } ?? "- Melde Ergebnisse mit dem Ordner oder der Datei als Pfad."
        return """
        # Chat im Terminal Cockpit

        Dieser Ordner gehört einem projektunabhängigen Chat. Er liegt in den Daten der App, nicht in den \
        Projekten des Nutzers.

        - Du arbeitest nur in diesem Ordner. Ergebnisse, Entwürfe, Bilder, Videos und Texte legst du hier \
        ab, dazu eine kurze `README.md` mit Stand und nächsten Schritten.
        - Die Projekte des Nutzers liest du nur, um Inhalte zu verstehen (README, Screenshots, Features). \
        Dort änderst, löschst, committest oder pushst du nichts.
        - Projektweise Inventur/Zusammenführung: hier nur lesend zusammenfassen; der \
        zuständige Projekt-Lead delegiert Repository-Änderungen an Worker. Eine \
        spätere Git-Freigabe ändert die Zuständigkeit dieser Chat-Session nicht.
        - Geheimnisse bleiben, wo sie sind: keine `.env`-Dateien, Schlüssel, Tokens, Zertifikate, \
        Zugangsdaten, Schlüsselbund- oder Browserdaten aus Projekten lesen oder kopieren.
        - Vorhandene Logins, Browsersitzungen und angemeldete Kommandozeilenwerkzeuge für externe \
        Plattformen nutzt du nicht ohne Freigabe des Nutzers.
        - Außenschritte (Konto anlegen, Posten, Hochladen, Senden, Veröffentlichen) erledigst du selbst, \
        aber erst, nachdem der Nutzer genau diesen Schritt in einer Frage freigegeben hat: eine Frage je \
        Schritt, und eine Freigabe gilt nur für den Schritt, den sie nennt. Frag als klare Ja/Nein-Frage \
        und warte auf die Antwort.
        - Passwörter, Codes und Tokens eines neuen Kontos gibt der Nutzer selbst ein, oder sie bleiben nur \
        dort, wo er es sagt. Du schreibst sie nie in diesen Ordner, die `README.md`, die Aufgabenliste \
        oder einen `cockpit_report`.
        - Bilder und Videos erzeugst du mit den eigenen Werkzeugen deines Agenten und speicherst sie hier.
        - Führe deine Aufgabenliste bzw. deinen Plan.
        \(report)
        - Ermittle Cockpit-Werkzeuge in jedem Turn neu und rufe die aktuell angebotene Form direkt auf.
        Wenn eine programmatische Toolliste `ALL_TOOLS` bereitsteht, suche darin nach Namen mit Endung
        `__cockpit_report` oder `__cockpit_note` und verwende `tools[gefundenerName]`. Einen früheren
        `mcp__`-Namen mit Server-Hash nie wiederverwenden. Ein fehlender Werkzeugeintrag belegt nur
        eine fehlende Tool-Brücke dieses Turns, nicht den Ausfall des Cockpit-MCP-Servers. Ein
        Shell-Echo ist kein Werkzeugaufruf. Starte keinen eigenen MCP-Server als Ersatz.
        """
    }
}

extension CockpitRootView {
    /// Once at start: the old workspace keys go, the Chats folder has its rules and the container
    /// is registered. The folder work runs detached; nothing here touches the user's projects.
    func registerChats() async {
        CockpitChats.removeLegacyKeys()
        if CockpitChats.registration == nil {
            let controller = projectController
            let rules = CockpitChats.rules(reportID: nil)
            let files = RuntimeProviderCatalog.instructionFiles
            CockpitChats.registration = Task {
                let store = ChatStore()
                do {
                    let root = try await Task.detached(priority: .utility) {
                        try store.prepareRoot(rules: rules, files: files)
                    }.value
                    await controller.ensureChatContainer(at: root, name: CockpitChats.containerName)
                } catch {
                    CockpitOrchestrationLog.logger.error("chats folder unavailable: \(String(describing: error))")
                }
            }
        }
        await CockpitChats.registration?.value
        if projectController.chatContainer == nil {
            await projectController.load()
        }
    }
}
