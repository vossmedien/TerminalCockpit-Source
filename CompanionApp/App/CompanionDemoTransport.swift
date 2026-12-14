#if DEBUG
    import CompanionAPI
    import Foundation

    /// Simulator Mac: mirrors chat before reply/result. "fehler" rejects, "offline" fails upload,
    /// and "warte" waits for free input; native control and automatic provisioning remain rejected.
    actor CompanionDemoTransport: CompanionTransport {
        private var items: [String: CompanionEnvelope] = [:]
        private var deleted = Set<String>()
        private let sessionID = CompanionDemoTransport.demoID(1)
        private let uploadDelay: Duration
        private var insertedLaterInbox = false
        private var interruptedTexts = Set<String>()
        private let goesOfflineAfterIgnore = ProcessInfo.processInfo.arguments.contains("--bulk-ignore-offline")
        private let macOffline = ProcessInfo.processInfo.arguments.contains("--demo-mac-offline")

        init(holdsUploads: Bool = false, fixtures: [CompanionEnvelope] = []) {
            // Bounded test-only hold, interrupted by terminating the own demo app in its regression.
            uploadDelay = holdsUploads ? .seconds(60) : .seconds(2)
            let now = Date()
            let arguments = ProcessInfo.processInfo.arguments
            let session = CompanionSessionSnapshot(
                sessionID: sessionID, project: "TerminalCockpit", title: "iOS-Bedienung", provider: "Claude",
                model: "Opus 5.5", account: "privat",
                status: arguments.contains("--demo-approval") ? .approval : .working,
                statusSince: now.addingTimeInterval(-600),
                goal: "Die iOS-App soll sich überall ohne Hängen bedienen lassen.", quota: 0.62, isPaused: false,
                messages: [
                    .init(at: now.addingTimeInterval(-300), text: "Tastatur-Toolbar mit „Fertig“ ergänzt."),
                    .init(at: now.addingTimeInterval(-60), text: "Zustellstatus im Chat eingebaut; Tests laufen."),
                ],
            )
            var question = CompanionQuestion(
                questionID: "demo-question", sessionID: sessionID, project: "TerminalCockpit",
                text: "Soll der Chat lange Antworten zunächst eingeklappt zeigen?", route: .terminal,
                askedAt: now.addingTimeInterval(-120), isTimeSensitive: false,
            )
            if arguments.contains("--demo-quick-answers") {
                question.textOptions = [
                    .init(key: "ja", label: "Ja, einklappen", answer: "Ja, lange Antworten einklappen"),
                    .init(key: "nein", label: "Nein, ganz zeigen", answer: "Nein, lange Antworten ganz zeigen"),
                ]
            }
            let orchestrator = CompanionOrchestratorSnapshot(
                isEnabled: true, mode: .suggest, isPaused: false, supervisedSessionIDs: [sessionID],
                quota: 0.48, tokensToday: 182_000, delegations: [], overlaps: [],
            )
            let greeting = CompanionChatMessage(
                messageID: UUID(), role: .coordinator, source: .mac,
                text: "Guten Morgen. Drei Sessions laufen, eine wartet auf deine Antwort.",
                createdAt: now.addingTimeInterval(-900),
            )
            for envelope in [
                try? CompanionEnvelope.encode(session), try? CompanionEnvelope.encode(question),
                try? CompanionEnvelope.encode(orchestrator), try? CompanionEnvelope.encode(greeting),
            ].compactMap(\.self) {
                items[envelope.recordName] = envelope
            }
            for envelope in Self.mercuryFixtures(now: now, originalSessionID: sessionID) {
                items[envelope.recordName] = envelope
            }
            if ProcessInfo.processInfo.arguments.contains("--history-inbox-fixture") {
                for envelope in Self.historyInbox(now: now, sessionID: sessionID) {
                    items[envelope.recordName] = envelope
                }
            }
            let queue = arguments.contains("--demo-question-queue") ? Self.questionQueueFixtures(now: now) : []
            for envelope in queue + fixtures {
                items[envelope.recordName] = envelope
            }
        }

        func isAccountAvailable() async -> Bool {
            true
        }

        func prepare(subscriptions _: [CompanionSubscription]) async throws {}

        func save(_ envelopes: [CompanionEnvelope]) async throws {
            try await Task.sleep(for: uploadDelay)
            for envelope in envelopes {
                guard let command = try? envelope.decode(CompanionCommand.self) else { continue }
                if command.text?.localizedCaseInsensitiveContains("offline") == true {
                    throw URLError(.notConnectedToInternet)
                }
                Task { await self.handle(command) }
            }
        }

        func delete(recordNames: [String], in _: CompanionZone) async throws {
            for name in recordNames {
                items[name] = nil
                deleted.insert(name)
            }
        }

        func changes(in zone: CompanionZone, since _: Data?) async throws -> CompanionChanges {
            var envelopes = items.values.filter { $0.kind.zone == zone }
            // `--demo-mac-offline` (TC#131): the Mac went quiet, so the iPhone shows its last state with the time.
            let isOffline = insertedLaterInbox && goesOfflineAfterIgnore || macOffline
            let sentAt = isOffline ? Date().addingTimeInterval(-600) : Date()
            if zone == .state, let beat = try? CompanionEnvelope.encode(CompanionHeartbeat(
                macName: "Demo-Mac", appBuild: "demo", accessLevel: .steer, sentAt: sentAt,
                dashboardURL: "https://cockpit.example/",
            )) {
                envelopes.append(beat)
            }
            return CompanionChanges(items: envelopes, deletedRecordNames: Array(deleted), token: nil)
        }

        func removeZones(_: [CompanionZone]) async throws {}
    }

    extension CompanionDemoTransport {
        private func handle(_ command: CompanionCommand) async {
            try? await Task.sleep(for: .seconds(1.5))
            if command.action == .updateInboxDisposition {
                handleInbox(command)
                return
            }
            if rejectsNativeControl(command) {
                return
            }
            if rejectAutomaticProjectChat(command) {
                return
            }
            let text = command.text ?? ""
            let rejected = text.localizedCaseInsensitiveContains("fehler")
            mirrorChat(command)
            if closesAsInterrupted(command) {
                return
            }
            let question = command.questionID.flatMap { id in
                items.values.lazy.compactMap { try? $0.decode(CompanionQuestion.self) }.first { $0.questionID == id }
            }
            if var question, command.action == .answerQuestion {
                question.isDelivering = true
                store(question)
            }
            if command.action.sessionAction == .instructSession, text.localizedCaseInsensitiveContains("warte") {
                store(CompanionCommandResult(
                    commandID: command.commandID, outcome: .rejected, reason: .alreadyProcessed, handledAt: Date(),
                    detail: "Wartet auf freie Eingabe: Die Session arbeitet noch.", waitsForFreeInput: true,
                    targetBinding: command.targetBinding,
                ))
            }
            try? await Task.sleep(for: .seconds(3))
            settleQuestion(question, command: command, rejected: rejected)
            replyToChat(command, text: text, rejected: rejected)
            storeResult(command, rejected: rejected)
        }

        private func rejectsNativeControl(_ command: CompanionCommand) -> Bool {
            guard [
                .changeSessionModel, .repairSession, .manageSchedule, .instructBoundSession,
                .pauseBoundSession, .resumeBoundSession,
            ].contains(command.action) else { return false }
            store(CompanionCommandResult(
                commandID: command.commandID, outcome: .rejected, reason: .notPermitted, handledAt: Date(),
                detail: "Die Demo führt keine native Steueraktion aus.", targetBinding: command.targetBinding,
            ))
            return true
        }

        private func rejectAutomaticProjectChat(_ command: CompanionCommand) -> Bool {
            guard command.projectRequest != nil else { return false }
            mirrorChat(command)
            store(CompanionCommandResult(
                commandID: command.commandID, outcome: .rejected, reason: .notPermitted, handledAt: Date(),
                detail: "Die Demo legt keinen nativen Projektkoordinator an.", projectRequest: command.projectRequest,
            ))
            return true
        }

        private func mirrorChat(_ command: CompanionCommand) {
            guard [.chat, .projectChat].contains(command.action) else { return }
            var mirror = CompanionChatMessage(
                messageID: command.commandID, role: .user, source: .iPhoneText, text: command.text ?? "",
                createdAt: command.createdAt,
            )
            mirror.targetBinding = command.targetBinding
            mirror.projectRequest = command.projectRequest
            store(mirror)
        }

        private func settleQuestion(_ question: CompanionQuestion?, command: CompanionCommand, rejected: Bool) {
            guard var question, command.action == .answerQuestion else { return }
            if rejected {
                question.isDelivering = nil
                store(question)
            } else if let envelope = try? CompanionEnvelope.encode(question) {
                items[envelope.recordName] = nil
                deleted.insert(envelope.recordName)
            }
        }

        private func replyToChat(_ command: CompanionCommand, text: String, rejected: Bool) {
            guard [.chat, .projectChat].contains(command.action), !rejected else { return }
            var reply = CompanionChatMessage(
                messageID: UUID(), role: .coordinator, source: .mac,
                text: command.imageData.map { "Bild erhalten (\($0.count / 1024) KB). Ich sehe es mir an." }
                    ?? "Verstanden: „\(text)“. Ich gebe es an TerminalCockpit weiter und melde mich, "
                    + "sobald die Session geantwortet hat.",
                createdAt: Date(),
            )
            reply.inReplyTo = command.commandID
            reply.targetBinding = command.targetBinding
            store(reply)
        }

        private func storeResult(_ command: CompanionCommand, rejected: Bool) {
            store(CompanionCommandResult(
                commandID: command.commandID, outcome: rejected ? .rejected : .executed,
                reason: rejected ? .failed : nil, handledAt: Date(),
                detail: rejected && command.action == .answerQuestion
                    ? "Die Eingabezeile der Session war 5 Minuten lang nicht frei (dort stand „/goal clear“). "
                    + "Bitte in der Session nachsehen und erneut senden." : nil,
                targetBinding: command.targetBinding,
            ))
        }

        func markInterrupted(_ text: String) -> Bool {
            interruptedTexts.insert(text).inserted
        }

        func store(_ item: some CompanionItem) {
            guard let envelope = try? CompanionEnvelope.encode(item) else { return }
            items[envelope.recordName] = envelope
        }

        private static func historyInbox(now: Date, sessionID: UUID) -> [CompanionEnvelope] {
            // Each demo launch is a new Mac event; persisted receipts must not match an older run.
            let occurrence = UUID().uuidString
            let sessions = ["Anderes Projekt", "Leeres Projekt"].compactMap { project in
                try? CompanionEnvelope.encode(CompanionSessionSnapshot(
                    sessionID: UUID(), project: project, title: "Getrennte Session", provider: "Codex", model: "Sol",
                    account: nil, status: .waiting, statusSince: now, goal: nil, quota: nil, isPaused: false,
                    messages: project == "Leeres Projekt" ? [] : [.init(at: now, text: "Nur im anderen Projekt.")],
                ))
            }
            return sessions + [
                try? CompanionEnvelope.encode(demoInbox(
                    occurrence + "-first", title: "Offene Rückfrage", sessionID: sessionID,
                    at: now.addingTimeInterval(-60), // older, else equal milliseconds leave the order to chance
                )),
                try? CompanionEnvelope.encode(demoInbox(
                    occurrence + "-second", title: "Zweite Mitteilung", sessionID: sessionID,
                )),
            ].compactMap(\.self)
        }

        private static func demoInbox(
            _ id: String, title: String, sessionID: UUID, at date: Date = Date(),
        ) -> CompanionInboxEvent {
            .init(
                eventID: id, eventRevision: 1, dispositionRevision: 0, eventKind: "question", status: "waiting",
                title: title, sourceLabel: "TerminalCockpit", visibility: "normal", readAt: nil, snoozedUntil: nil,
                createdAt: date, updatedAt: date, sessionID: sessionID, scheduleID: nil,
            )
        }

        private func handleInbox(_ command: CompanionCommand) {
            guard let mutation = command.inboxMutation, let event = items.values.lazy
                .compactMap({ try? $0.decode(CompanionInboxEvent.self) })
                .first(where: { $0.eventID == mutation.eventID }),
                event.eventRevision == mutation.eventRevision,
                event.dispositionRevision == mutation.dispositionRevision else {
                store(CompanionCommandResult(
                    commandID: command.commandID, outcome: .rejected, reason: .failed, handledAt: Date(),
                ))
                return
            }
            store(CompanionInboxEvent(
                eventID: event.eventID, eventRevision: event.eventRevision,
                dispositionRevision: event.dispositionRevision + 1, eventKind: event.eventKind, status: event.status,
                title: event.title, sourceLabel: event.sourceLabel,
                visibility: mutation.operation == .ignore ? "ignored"
                    : mutation.operation == .restore ? "normal" : event.visibility,
                readAt: mutation.operation == .markRead ? Date() : event.readAt,
                snoozedUntil: nil, createdAt: event.createdAt, updatedAt: Date(), sessionID: event.sessionID,
                scheduleID: event.scheduleID,
            ))
            store(CompanionCommandResult(
                commandID: command.commandID, outcome: .executed, reason: nil, handledAt: Date(),
            ))
            if mutation.operation == .ignore, !insertedLaterInbox {
                insertedLaterInbox = true
                store(Self.demoInbox(UUID().uuidString, title: "Neue spätere Mitteilung", sessionID: sessionID))
            }
        }
    }
#endif
