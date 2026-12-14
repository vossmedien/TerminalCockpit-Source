import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func companionMessages(
        _ session: WorkspaceSession, _ live: OrchestrationRuntimeSnapshot?,
        _ batch: CompanionSessionBatch? = nil,
    ) -> [CompanionSessionSnapshot.Message] {
        let cache = CockpitCompanionMessages.shared
        var incoming: [CompanionSessionSnapshot.Message] = []
        if session.isClaudeSession, let replies = ClaudeActivityMonitor.shared.recentReplies[session.id],
           !replies.isEmpty {
            incoming = replies.map { CompanionSessionSnapshot.Message(
                at: $0.date ?? session.updatedAt, text: $0.text, isObservedTime: $0.date == nil,
            ) }
        }
        if incoming.isEmpty, let live {
            let texts = live.recentMessages.compactMap(OrchestrationController.agentText)
                .suffix(CompanionSessionSnapshot.maximumMessages)
            if !texts.isEmpty {
                incoming = texts.map { CompanionSessionSnapshot.Message(
                    at: live.capturedAt, text: $0, isObservedTime: true,
                ) }
            }
        }
        if let reference = companionHistoryReference(session) {
            let messages = CockpitCompanionHistory.shared.messages(for: reference)
            if !messages.isEmpty {
                // Native IDs and the stable retained native window are the stronger source.
                incoming = messages
            }
        }
        if incoming.isEmpty, let last = (batch?.lastMessages ?? orchestration?.nativeLastMessages)?[session.id] {
            incoming = [.init(at: session.updatedAt, text: last, isObservedTime: true)]
        }
        return cache.merge(incoming, for: session)
    }

    func companionHistoryReference(_ session: WorkspaceSession) -> CockpitCompanionHistory.Reference? {
        guard !session.isClaudeSession, let threadID = session.threadID else { return nil }
        return .init(
            sessionID: session.id, accountID: session.accountID, threadID: threadID,
            historyAccountID: session.effectiveHistoryAccountID,
        )
    }

    func refreshCompanionHistory() {
        guard let commands = sessionCommands else { return }
        let references = workspaceSessions.compactMap(companionHistoryReference)
        CockpitCompanionHistory.shared.refresh(references) { reference in
            try await commands.readVisibleHistory(
                accountID: reference.accountID, threadID: reference.threadID,
                limits: .init(
                    maximumMessages: CompanionSessionSnapshot.maximumMessages,
                    maximumCharacters: CompanionSessionSnapshot.maximumMessages
                        * CompanionSessionSnapshot.maximumMessageLength,
                ),
            )
        }
    }
}
