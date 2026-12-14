import CompanionAPI
import Foundation
import Observation
import UIKit
import VoiceConversationAPI

/// Sends confirmed commands to the Mac and tracks them until the Mac's result arrives.
@MainActor
@Observable
final class CompanionCommands {
    struct Pending: Identifiable, Equatable {
        let command: CompanionCommand
        var id: UUID {
            command.commandID
        }
    }

    private(set) var pending: [UUID: Pending] = [:]
    private(set) var sendError: String?
    func recordSendError(_ message: String?) {
        sendError = message
    }

    /// Chat messages typed on this iPhone, shown at once and followed until the orchestrator answered.
    private(set) var outbox: [OutgoingChat] = []
    private(set) var chatCacheError: String?
    @ObservationIgnored private var resentThisRun: Set<UUID> = []
    @ObservationIgnored var throttlePatience: TimeInterval = 90
    /// Answers, choices and instructions from this iPhone until the Mac's verdict (the banner).
    var deliveries: [TrackedDelivery] = []
    /// Exposed independently of transport errors: the upload never starts when its receipt cannot be saved.
    var deliveryStorageError: String?
    /// Identifies each local storage failure, including repeated identical messages.
    var deliveryStorageFailureRevision: UInt64 = 0
    /// Local message acknowledgement only; no receipt, store health or transport outcome changes.
    private(set) var acknowledgedDeliveryStorageFailureRevision: UInt64?
    @ObservationIgnored let deliveryStore: CompanionDeliveryStore
    @ObservationIgnored var retainedPictures = CompanionRetainedPictures()
    @ObservationIgnored private(set) var deliveryStoreAvailable = true
    /// Commands whose upload to iCloud is running now.
    var uploading = Set<UUID>()
    /// Bumped when a question is put off or marked done here.
    var hiddenRevision = 0
    /// The last verdict that arrived, for one haptic per verdict.
    var verdictEvent: DeliveryVerdictEvent?
    @ObservationIgnored let sync: CompanionSync
    @ObservationIgnored var measurementLog: UserDefaults? = PushLog.defaults // TC#59 measurement; nil in tests
    @ObservationIgnored private let chatStore: CompanionChatOutbox.Store

    init(
        sync: CompanionSync, deliveryStore: CompanionDeliveryStore = .standard(),
        chatStore: CompanionChatOutbox.Store = .standard,
    ) {
        self.sync = sync
        self.deliveryStore = deliveryStore
        self.chatStore = chatStore
        do {
            deliveries = try deliveryStore.load()
        } catch {
            deliveryStoreAvailable = false
            recordStorageFailure(String(
                localized: "Gespeicherter Zustellverlauf nicht lesbar: \(error.localizedDescription)",
            ))
        }
        do {
            outbox = try chatStore.load()
        } catch {
            chatCacheError = String(localized: "Gespeicherte Nachrichten konnten nicht gelesen werden")
        }
        // Every sync settles verdicts and reports refusals: while open, and in the background with each
        // push of the alerts zone. A refused answer, choice or delegation decision brings one (the Mac
        // saves its question again); an instruction's verdict waits until the app is opened.
        sync.onApplied = { [weak self] in
            guard let self else { return }
            await settleDeliveries()
            let received = CompanionChatOutbox.reconciled(outbox, with: sync)
            if received != outbox {
                outbox = received
                persistChatOutbox()
            }
            resendUnconfirmedChats()
        }
        CompanionIngressReceipts.export(outbox, sync: sync)
        installInboxActions()
        installReceipts()
    }

    /// Returns the command's identifier, or nil when it could not be written (the caller keeps its draft).
    /// With a `label` the command is tracked in the delivery banner until the Mac's verdict.
    @discardableResult
    func send(
        _ action: CompanionCommand.Action, questionID: String? = nil, sessionID: UUID? = nil, text: String? = nil,
        imageData: Data? = nil, commandID: UUID = UUID(), createdAt: Date = Date(), pageKey: String? = nil,
        label: String? = nil, questionAskedAt: Date? = nil,
        sourceAccountID: UUID? = nil, sourceThreadID: String? = nil,
        targetBinding: CompanionSessionBinding? = nil,
    ) async -> UUID? {
        var command = CompanionCommand(
            commandID: commandID, action: action, questionID: questionID, sessionID: sessionID, text: text,
            imageData: imageData, deviceName: UIDevice.current.name, createdAt: createdAt,
        )
        command.pageKey = pageKey
        command.sourceAccountID = sourceAccountID
        command.sourceThreadID = sourceThreadID
        command.targetBinding = targetBinding
        return await send(command, label: label, questionAskedAt: questionAskedAt)
    }

    @discardableResult
    func send(_ command: CompanionCommand, label: String? = nil, questionAskedAt: Date? = nil) async -> UUID? {
        if case let .sent(id) = await sendOutcome(command, label: label, questionAskedAt: questionAskedAt) {
            return id
        }
        return nil
    }

    func sendOutcome(
        _ command: CompanionCommand, label: String? = nil, questionAskedAt: Date? = nil,
    ) async -> CompanionCommandSendOutcome {
        guard acceptsOriginalWireFormat(command) else { return .knownUnsent }
        let commandID = command.commandID
        if let label {
            guard track(command, label: label, questionAskedAt: questionAskedAt) else { return .knownUnsent }
            uploading.insert(commandID)
        }
        defer { uploading.remove(commandID) }
        guard await prepareConnectionForSend() else {
            if label != nil {
                markNeverStarted(commandID)
            }
            return .knownUnsent
        }
        do {
            try await saveWaitingOutThrottle(command)
            logSent(command)
            // Only the identity stays, not the picture.
            pending[command.commandID] = Pending(command: command.withoutImage())
            sendError = nil
            if label != nil {
                markUpload(commandID, failed: false)
            }
            return .sent(command.commandID)
        } catch is CompanionCommandThrottled {
            sendError = CompanionCommandThrottled.text
            if label != nil {
                markNeverStarted(commandID)
            }
            return .knownUnsent
        } catch {
            sendError = error.localizedDescription
            // It may have arrived: its receipt still counts.
            logSent(command)
            if label != nil {
                markUpload(commandID, failed: true)
            }
            return .uncertain
        }
    }
}

extension CompanionCommands {
    /// Returns its stable command ID only after local persistence. Nil keeps the composer's draft/image.
    @discardableResult
    func sendChat(
        _ text: String, image: Data? = nil, store: CompanionChatOutbox.Store? = nil,
        target: CompanionSessionBinding? = nil, projectRequest: CompanionProjectChatRequest? = nil,
    ) -> UUID? {
        guard acceptsChatTarget(target, projectRequest: projectRequest) else { return nil }
        // Decoded once here; decoding the JPEG on every render made scrolling stutter.
        let thumbnail = image.flatMap { ChatImage.thumbnail($0, maxSide: 520) }
        let entry = OutgoingChat(
            text: text, image: image, thumbnail: thumbnail, targetBinding: target, projectRequest: projectRequest,
            isLeadMessage: projectRequest.flatMap { project(offering: $0) }?.takesLeadMessages,
        )
        guard persistChatOutbox(outbox + [entry], store: store) else { return nil }
        Task { await upload(entry.id) }
        return entry.plannedCommandID
    }

    /// Manual retry keeps an uncertain upload's ID and time within its lifetime. After expiry, only a
    /// known refusal, a command that never uploaded or one the Mac shows it never got takes a new ID.
    func retryChat(_ id: UUID, now: Date = Date()) {
        guard let index = outbox.firstIndex(where: { $0.id == id }), canRetry(outbox[index], now: now) else { return }
        restartUpload(at: index, now: now)
    }

    /// An upload that may not have arrived goes again under its own ID, once per run: the Mac takes a
    /// command ID once, and one cut off by a restart or a dead network would stay unclear for good.
    func resendUnconfirmedChats(now: Date = Date()) {
        for entry in outbox where !resentThisRun.contains(entry.id) && canResendUnconfirmed(entry, now: now) {
            resentThisRun.insert(entry.id)
            guard let index = outbox.firstIndex(where: { $0.id == entry.id }) else { continue }
            restartUpload(at: index, now: now)
        }
    }

    private func restartUpload(at index: Int, now: Date) {
        let id = outbox[index].id
        let planned = outbox[index].plannedCommandID
        if sync.results[planned] != nil || outbox[index].verdict != nil || isProvenUnarrived(outbox[index], now: now)
            || (!outbox[index].uploadUncertain
                && now >= outbox[index].plannedAt.addingTimeInterval(CompanionCommand.lifetime - 30)) {
            outbox[index].plannedCommandID = UUID()
            outbox[index].plannedAt = now
            outbox[index].verdict = nil
            outbox[index].receivedAt = nil
        }
        outbox[index].uploadError = nil
        outbox[index].commandID = nil
        outbox[index].uploadUncertain = false
        outbox[index].uploadInFlight = true
        guard persistChatOutbox() else {
            stopChatBeforeUpload(id)
            return
        }
        Task { await upload(id) }
    }

    @discardableResult private func persistChatOutbox(
        _ candidate: [OutgoingChat]? = nil, store: CompanionChatOutbox.Store? = nil,
    ) -> Bool {
        do {
            let retained = try (store ?? chatStore).save(candidate ?? outbox)
            outbox = retained
            chatCacheError = nil
            CompanionIngressReceipts.export(outbox, sync: sync)
            return true
        } catch {
            chatCacheError = (error as? CompanionChatRetention.Failure)?.localizedDescription
                ?? String(localized: "Nachrichten konnten lokal nicht gesichert werden")
            return false
        }
    }

    func recordStorageFailure(_ message: String) {
        deliveryStorageError = message
        deliveryStorageFailureRevision &+= 1
        acknowledgedDeliveryStorageFailureRevision = nil
    }

    func acknowledgeDeliveryStorageFailure(_ revision: UInt64) {
        guard revision == deliveryStorageFailureRevision else { return }
        acknowledgedDeliveryStorageFailureRevision = revision
    }

    func recordDeliveryFailure(_ message: String?) {
        sendError = message
    }

    private func stopChatBeforeUpload(_ id: UUID) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[index].uploadInFlight = false
        outbox[index].uploadError = String(localized: "Nicht gesendet – lokale Sicherung fehlgeschlagen")
    }

    /// Drops pending entries the Mac has answered or that expired unanswered.
    func prune(now: Date = Date()) {
        pending = pending.filter { id, entry in
            sync.results[id] == nil && entry.command.expiresAt > now
        }
    }

    func voiceReply(for request: VoiceBackendRequest) -> VoiceBackendReply? {
        guard let reply = sync.voiceReplies[request.id]?.reply, reply.matches(request) else { return nil }
        return reply
    }
}

private extension CompanionCommands {
    func upload(_ id: UUID) async {
        guard let entry = outbox.first(where: { $0.id == id }) else { return }
        guard entry.hasSupportedChatAction else {
            stopChatBeforeUpload(id)
            recordDeliveryFailure(String(localized: "Originaler Chatbefehl nicht unterstützt – Status am Mac prüfen"))
            persistChatOutbox()
            return
        }
        let outcome = await sendOutcome(entry.command)
        guard let index = outbox.firstIndex(where: { $0.id == id }),
              outbox[index].plannedCommandID == entry.plannedCommandID else { return }
        if case let .sent(commandID) = outcome {
            outbox[index].commandID = commandID
        }
        outbox[index].uploadInFlight = false
        if case .uncertain = outcome {
            outbox[index].uploadUncertain = true
            outbox[index].uploadError = nil
        } else if case .knownUnsent = outcome {
            outbox[index].uploadUncertain = false
            outbox[index].uploadError = sendError ?? String(localized: "Nicht gesendet – Mac-Status nicht aktuell")
        } else {
            outbox[index].uploadUncertain = false
            outbox[index].uploadError = nil
        }
        persistChatOutbox()
        if case .sent = outcome {
            await sync.refresh()
        }
    }
}
