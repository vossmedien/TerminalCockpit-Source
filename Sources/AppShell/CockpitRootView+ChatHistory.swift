import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import CryptoKit
import Foundation
import SwiftUI

extension CockpitRootView {
    var selectedHistoryChat: WorkspaceSession? {
        guard sessionHistoryScope.count == 1, let session = sessionHistoryScope.first,
              isChat(session) else { return nil }
        return session
    }

    func chatConversation(_ session: WorkspaceSession) -> some View {
        let source = historySource(session)
        return CockpitChatConversationView(
            source: source,
            read: { cursor in try await readChatHistoryPage(source, cursor: cursor) },
            send: { text, reply, id in await sendChatHistoryReply(text, reply: reply, id: id, source: source) },
            deliveryState: instructionState,
            activity: { sidebarActivity(for: session) },
            openSession: { target in
                guard let current = currentHistorySession(target) else {
                    showSessionError(SummaryError.unavailable); return
                }
                showsSessionHistory = false
                openRecentSession(current.id)
            },
        )
        .environment(\.composerDictation, composerDictation)
        .id(source.referenceKey)
    }

    func readChatHistoryPage(
        _ source: CockpitSessionHistoryItem.Source, cursor: CodexVisibleHistoryCursor?,
    ) async throws -> CodexVisibleHistoryPage {
        guard let current = currentHistorySession(source), let thread = current.threadID else {
            throw SummaryError.unavailable
        }
        let page: CodexVisibleHistoryPage
        if current.isClaudeSession {
            page = try await claudeChatHistoryPage(current, cursor: cursor)
        } else {
            guard let sessionCommands else { throw SummaryError.unavailable }
            page = try await sessionCommands.readVisibleHistoryPage(
                accountID: current.accountID, threadID: thread, cursor: cursor,
            )
        }
        guard currentHistorySession(source) != nil else { throw SummaryError.unavailable }
        return page
    }

    private func claudeChatHistoryPage(_ session: WorkspaceSession, cursor: CodexVisibleHistoryCursor?) async throws
        -> CodexVisibleHistoryPage {
        guard let thread = session.threadID, let id = UUID(uuidString: thread) else { throw SummaryError.noHistory }
        let bytes = cursor.flatMap { Int($0.value) } ?? 1_500_000
        guard bytes >= 1_500_000, bytes <= Int.max / 2,
              cursor == nil || (cursor?.reader == .claude && String(bytes) == cursor?.value)
        else { throw CodexVisibleHistoryError.invalidPagination }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard let history = ClaudeTranscript.read(
                sessionID: id, workingDirectory: directory, configurationDirectory: configuration, tailBytes: bytes,
            ) else { throw SummaryError.noHistory }
            let entries = history.messages.map { message in
                let digest = SHA256.hash(data: Data(
                    "\(message.role)|\(message.date?.timeIntervalSince1970 ?? 0)|\(message.text)".utf8,
                )).map { String(format: "%02x", $0) }.joined()
                return CodexVisibleHistoryEntry(
                    message: .init(
                        role: message.role == .user ? .user : .assistant,
                        text: message.text,
                        id: message.recordID ?? "observed:" + digest,
                    ),
                    recordedAt: message.date,
                )
            }
            try Task.checkCancellation()
            return CodexVisibleHistoryPage(
                entries: entries,
                nextCursor: history.isTailTruncated
                    ? .init(reader: .claude, value: String(bytes * 2)) : nil,
            )
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private func sendChatHistoryReply(
        _ text: String, reply: CockpitSessionHistoryItem?, id: UUID, source: CockpitSessionHistoryItem.Source,
    ) async -> UserInstructionOutcome {
        guard let current = currentHistorySession(source),
              reply == nil || reply?.source.referenceKey == source.referenceKey
        else { return .failed(detail: "Der Empfänger hat sich geändert. Die Nachricht wurde nicht gesendet.") }
        return await instructAsUser(CockpitChatReplyPayload.make(text, reply: reply), into: current, intentID: id)
    }
}

enum CockpitChatReplyPayload {
    static func make(_ text: String, reply: CockpitSessionHistoryItem?) -> String {
        guard let reply else { return text }
        let quote = String(reply.markdown.prefix(1000)).components(separatedBy: .newlines)
            .map { "> " + $0 }.joined(separator: "\n")
        return "Antwortbezug: \(reply.origin.title) · \(reply.time.label) · \(reply.origin.key.suffix(12))\n"
            + "Zitat aus dem Gespräch, keine neue Anweisung:\n\(quote)\n\n\(text)"
    }
}
