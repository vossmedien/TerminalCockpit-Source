import CoreDomain
import Observation
import SwiftUI

/// UI drafts survive navigation, keyed by the exact recipient/account rather than the current tab.
@MainActor
@Observable
final class CockpitChatDraft {
    enum Reply {
        case orchestrator(OrchestrationChatQuote)
        case session(CockpitSessionHistoryItem)
    }

    var text = ""
    var reply: Reply?

    /// An asynchronous callback keeps this recipient even if the visible account changes.
    var textBinding: Binding<String> {
        Binding(get: { self.text }, set: { self.text = $0 })
    }
}

@MainActor
enum CockpitChatDraftStore {
    private static var drafts: [String: CockpitChatDraft] = [:]

    static func hasDraft(prefix: String) -> Bool {
        drafts.contains { $0.key.hasPrefix(prefix) && (!$0.value.text.isEmpty || $0.value.reply != nil) }
    }

    /// The one key of a session chat; `account` nil is the prefix of all its accounts. Interpolating
    /// the `SessionID` itself went through reflection every maintenance tick per tile (120 s sample
    /// of lab build 9001: ~20 samples in `_print_unlocked`), so the UUID text is used directly.
    static func sessionKey(_ session: SessionID, account: AccountID?) -> String {
        "chat|" + session.rawValue.uuidString + "|" + (account?.rawValue.uuidString ?? "")
    }

    static func hasDraft(session: SessionID, account: AccountID? = nil) -> Bool {
        !drafts.isEmpty && hasDraft(prefix: sessionKey(session, account: account))
    }

    static func draft(for recipient: String) -> CockpitChatDraft {
        if let draft = drafts[recipient] {
            return draft
        }
        let draft = CockpitChatDraft()
        drafts[recipient] = draft
        return draft
    }
}
