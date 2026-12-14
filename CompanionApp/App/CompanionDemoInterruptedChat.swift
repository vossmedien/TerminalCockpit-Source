#if DEBUG
    import CompanionAPI
    import Foundation

    extension CompanionDemoTransport {
        private static var showsInterruptedChat: Bool {
            ProcessInfo.processInfo.arguments.contains("--demo-interrupted-chat")
        }

        /// Opt-in projection fixture only: what an external agent's lines look like in the conversation.
        static func agentLineFixtures(now: Date) -> [CompanionEnvelope] {
            guard showsInterruptedChat else { return [] }
            var task = CompanionChatMessage(
                messageID: demoID(0xC0), role: .user, source: .mac,
                text: "Demo: Prüfe die Zustellung an den Lead und melde das Ergebnis.",
                createdAt: now.addingTimeInterval(-500),
            )
            task.informationalProvenance = CompanionChatMessage.operatorTaskProvenance
            var information = CompanionChatMessage(
                messageID: demoID(0xC1), role: .user, source: .mac, text: "Demo: Build 1790 liegt bereit.",
                createdAt: now.addingTimeInterval(-400),
            )
            information.informationalProvenance = "externalAgentInformation"
            return [task, information].compactMap { try? CompanionEnvelope.encode($0) }
        }

        /// The Mac's side of a restart while a chat was open: its first delivery of a text ends this
        /// way, as `CompanionCommandLedger` and `noteInterruptedChatRequest` leave it. A repeat is answered.
        /// "Sag dem Lead" stands for a chat whose action may have run: unclear, nothing to repeat.
        func closesAsInterrupted(_ command: CompanionCommand) -> Bool {
            guard Self.showsInterruptedChat, command.action == .chat, let text = command.text,
                  markInterrupted(text) else { return false }
            let mayHaveActed = text.hasPrefix("Sag dem Lead")
            let detail = mayHaveActed
                ? CompanionCommandResult.chatEffectUnclearDetail : CompanionCommandResult.chatInterruptedDetail
            var reply = CompanionChatMessage(
                messageID: UUID(), role: .coordinator, source: .mac, text: detail, createdAt: Date(),
            )
            reply.inReplyTo = command.commandID
            reply.failed = true
            store(reply)
            store(CompanionCommandResult(
                commandID: command.commandID, outcome: .rejected, reason: mayHaveActed ? .alreadyProcessed : .failed,
                handledAt: Date(), detail: detail,
            ))
            return true
        }
    }
#endif
