import Foundation
import Observation

/// Which screen a tapped notification or a sent message should open.
@MainActor
@Observable
final class CompanionRouter {
    enum Tab: Hashable {
        case now, conversations, inbox
    }

    var tab = Tab.now
    /// What the "Gespräche" tab has open; a message sent from the bar lands here, at its status.
    var conversationPath: [CompanionRecipient] = []
    var showsSettings = false
    var openedSessionID: UUID?
    /// The opened session starts with its message field focused ("Nachricht" on a card).
    var composesInSession = false
    /// An orchestrator message the next chat message answers, quoted above the field.
    var chatReplyQuote: String?
    /// The question a tapped notification or card opens, to answer it right away.
    var answeringQuestionID: String?
    var showsVoice = false
    /// The quota sheet over "Jetzt" (TC#131).
    var showsQuota = false

    /// A conversation has its own field; the bar steps aside and the tabs with it.
    var isInConversation: Bool {
        tab == .conversations && !conversationPath.isEmpty
    }

    /// `--screen <name>` opens one screen directly, for screenshots from the Mac
    /// (`devicectl device process launch … --screen inbox`).
    static var requestedScreen: String? {
        argument("--screen")
    }

    /// `--demo` (Debug builds only) talks to a simulated Mac instead of iCloud.
    static var isDemo: Bool {
        ProcessInfo.processInfo.arguments.contains("--demo")
    }

    static func argument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    init() {
        switch Self.requestedScreen {
        case "conversations": tab = .conversations
        case "orchestrator": openConversation(.orchestrator)
        case "inbox": tab = .inbox
        case "settings": showsSettings = true
        case "voice": showsVoice = true
        case "quota": showsQuota = true
        default: break
        }
    }

    func openConversation(_ recipient: CompanionRecipient) {
        tab = .conversations
        conversationPath = [recipient]
    }
}
