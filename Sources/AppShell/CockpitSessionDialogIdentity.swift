import CoreDomain
import CryptoKit
import Foundation

/// The identity a `cockpit_session_answer` request carries: the exact question instance, its open
/// page and the tile's session binding. A request naming it never selects the same number in a
/// successor question (possibly an approval) once the user answered or replaced the dialog. A
/// request without it answers whatever dialog is open when the app takes it (user decision 20.10.2026).
@MainActor
enum CockpitSessionDialogIdentity {
    struct Binding: Equatable {
        let accountID: AccountID
        let threadID: String?
        let processIdentifier: Int32?
    }

    static func token(_ question: CockpitQuestion, binding: Binding) -> String {
        var nativeItem = ""
        if case let .codexAsync(itemID) = question.route {
            nativeItem = itemID
        }
        // Native occurrences identify the instance; askedAt may be a later live observation.
        let askedAt = nativeItem.isEmpty ? question.askedAt.map { String($0.timeIntervalSince1970) } ?? "" : ""
        let page = question.apiQuestionPageKey
            ?? (question.choices.isEmpty ? "" : CockpitQuestionChoiceNotifications.pageKey(of: question))
        let parts = [
            question.id, question.question, question.routeName, nativeItem, question.occurrenceID ?? "",
            question.dialogOccurrenceKey ?? "", askedAt,
            page, question.nativeOptions.joined(separator: "\u{1E}"),
            binding.accountID.rawValue.uuidString, binding.threadID ?? "",
            binding.processIdentifier.map(String.init) ?? "",
        ]
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return "dlg-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// A Claude permission dialog: `occurrence` is its hook request ID, or the time of the hook report that
    /// opened Claude's own dialog, so a later dialog with the same text and options gets another identity.
    static func permissionToken(
        route: String, occurrence: String, text: String, options: [String], binding: Binding,
    ) -> String {
        let parts = [
            "permission", route, occurrence, text, options.joined(separator: "\u{1E}"),
            binding.accountID.rawValue.uuidString, binding.threadID ?? "",
            binding.processIdentifier.map(String.init) ?? "",
        ]
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return "perm-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// A named dialog must be the one open right now; without a name the open one is meant.
    static func admits(expected: String?, current: String) -> Bool {
        expected.map { $0 == current } ?? true
    }
}

extension CockpitRootView {
    func dialogBinding(_ sessionID: SessionID) -> CockpitSessionDialogIdentity.Binding? {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }) else { return nil }
        let runtime = runtimeStore.runtime(for: sessionID)
        return .init(
            accountID: session.accountID, threadID: session.threadID,
            processIdentifier: runtime?.lifecycle.isRunning == true ? runtime?.lifecycle.processIdentifier : nil,
        )
    }

    /// The identity of the one question open in the tile, as a receipt names it.
    func openDialogToken(_ sessionID: SessionID) -> String? {
        guard let question = openDialogQuestion(sessionID), let binding = dialogBinding(sessionID) else { return nil }
        return CockpitSessionDialogIdentity.token(question, binding: binding)
    }
}
