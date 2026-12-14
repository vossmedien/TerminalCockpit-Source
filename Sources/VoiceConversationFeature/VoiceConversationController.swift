import Foundation
import Observation
import OSLog
import VoiceConversationAPI

let voiceControllerLog = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "voice")

/// The same conversation lifecycle drives both native apps. Backend work has its own lifetime.
@MainActor
@Observable
public final class VoiceConversationController {
    public enum Phase: Equatable { case idle, connecting, listening, thinking, working, speaking, muted, closing,
                                        failed(String)
    }

    public internal(set) var phase: Phase = .idle
    public internal(set) var record: VoiceConversationHistory.Record
    public internal(set) var level: Float = 0
    public internal(set) var isMuted = false
    public internal(set) var usageSeconds: Double = 0
    public internal(set) var usageFinal = false
    public internal(set) var sessionID: String?
    public internal(set) var pendingCount = 0
    public internal(set) var waitingSince: Date?
    /// Set when the answers' output looks muted or silent; shown in the conversation window.
    public internal(set) var outputNotice: String?
    @ObservationIgnored var awaitingVoiceResponse = false
    public var targetSessionID: UUID? {
        get {
            if let target = record.selectedTarget {
                return target.sessionID
            }
            return record.requests.last?.targetSessionID
        }
        set {
            didSelectTarget = true
            let name = newValue == targetSessionID ? targetName
                : newValue == nil ? "Orchestrator" : "Ausgewählte Session"
            record.selectedTarget = .init(
                sessionID: newValue, name: name,
            )
            history.save(record)
        }
    }

    /// A target that stopped or closed is no target: every turn to it was refused (29.09.2026,
    /// turn after turn to a merged worker's closed tile). The conversation goes back to the
    /// orchestrator, which answers or starts a new session.
    public func dropTarget(unlessIn available: Set<UUID>) {
        // Never mid-conversation or while a turn to the target is still on its way.
        guard !isActive, pendingCount == 0, let id = targetSessionID, !available.contains(id) else { return }
        voiceControllerLog.notice("voice target \(id.uuidString, privacy: .public) is gone; back to the orchestrator")
        targetSessionID = nil
    }

    public var targetName: String {
        get { record.selectedTarget?.name ?? (targetSessionID == nil ? "Orchestrator" : "Ausgewählte Session") }
        set {
            guard newValue != targetName || record.selectedTarget == nil else { return }
            record.selectedTarget = .init(sessionID: targetSessionID, name: newValue)
            history.save(record)
        }
    }

    @ObservationIgnored let transport: any VoiceLiveTransport
    @ObservationIgnored let audio: any VoiceDuplexAudio
    @ObservationIgnored let history: VoiceConversationHistory
    @ObservationIgnored let synchronization: (any VoiceConversationSynchronizing)?
    @ObservationIgnored let backend: @MainActor (VoiceBackendRequest) async -> VoiceBackendReply
    @ObservationIgnored var generation = UUID()
    @ObservationIgnored var seenEvents = Set<String>()
    @ObservationIgnored var turnID = UUID()
    @ObservationIgnored var currentRole: VoiceConversationMessage.Role?
    @ObservationIgnored var assistantStartedAt = Date.distantPast
    /// The backend result whose short version the voice is speaking now.
    @ObservationIgnored var speakingInto: UUID?
    @ObservationIgnored var pendingHistorySave: Task<Void, Never>?
    @ObservationIgnored var inputText = ""
    @ObservationIgnored var lastDelegatedText = ""
    @ObservationIgnored var playbackActive = false
    @ObservationIgnored var lastActivity = Date()
    @ObservationIgnored var audioTask: Task<Void, Never>?
    @ObservationIgnored var idleTask: Task<Void, Never>?
    @ObservationIgnored var inputContinuation: AsyncStream<Data>.Continuation?
    @ObservationIgnored var inputStream: AsyncStream<Data>?
    @ObservationIgnored var transcriptFragments: [(start: Int, end: Int, text: String)] = []
    @ObservationIgnored var delegatedThroughMS = -1
    @ObservationIgnored var suppressPlaybackUntil = Date.distantPast
    @ObservationIgnored var syncTask: Task<Void, Never>?
    @ObservationIgnored var leaseWatchTask: Task<Void, Never>?
    @ObservationIgnored var lastLeaseRefresh = Date()
    @ObservationIgnored private var didSelectTarget = false
    private static var activeController: UUID?
    @ObservationIgnored private let controllerID = UUID()

    public init(
        transport: any VoiceLiveTransport, audio: any VoiceDuplexAudio,
        history: VoiceConversationHistory = VoiceConversationHistory(),
        synchronization: (any VoiceConversationSynchronizing)? = nil,
        backend: @escaping @MainActor (VoiceBackendRequest) async -> VoiceBackendReply,
    ) {
        self.transport = transport
        self.audio = audio
        self.history = history
        self.synchronization = synchronization
        self.backend = backend
        record = history.load()
        transport.onEvent = { [weak self] in self?.receive($0) }
        audio.onInput = { [weak self] data, level in self?.capture(data, level: level) }
        audio.onPlayback = { [weak self] active in
            guard let self else { return }
            playbackActive = active
            if active {
                awaitingVoiceResponse = false
            }
            updatePhase()
        }
        audio.onInterruption = { [weak self] reason in
            Task { await self?.stop(reason: reason) }
        }
    }

    /// The message still being spoken or transcribed, shown dimmed until its turn ends.
    public var liveMessageID: UUID? {
        isActive && currentRole != nil ? record.messages.last?.id : nil
    }

    public var isActive: Bool {
        sessionID != nil || phase == .connecting
    }

    public func start() async {
        guard !isActive, phase != .closing else { return }
        guard Self.activeController == nil || Self.activeController == controllerID else {
            phase = .failed("Ein Gespräch ist bereits in einem anderen Fenster geöffnet.")
            return
        }
        Self.activeController = controllerID
        let attempt = UUID()
        generation = attempt
        phase = .connecting
        waitingSince = Date()
        awaitingVoiceResponse = false
        usageSeconds = 0
        usageFinal = false
        isMuted = false
        seenEvents.removeAll()
        currentRole = nil
        inputText = ""
        lastDelegatedText = ""
        transcriptFragments = []
        delegatedThroughMS = -1
        suppressPlaybackUntil = .distantPast
        lastActivity = Date()
        do {
            try await acquireHistory()
            guard generation == attempt else { await synchronization?.release(record); return }
            history.save(record, replacingConversation: true)
            lastLeaseRefresh = Date()
            startSynchronization()
            prepareInputStream()
            try await audio.start()
            guard generation == attempt else { audio.stop(); return }
            outputNotice = audio.outputNotice
            audio.playCue()
            try await transport.connect(history: record.messages, context: startupContext)
            guard generation == attempt else { return }
            startIdleWatch()
        } catch {
            guard generation == attempt else { return }
            await stop(reason: error.localizedDescription)
        }
    }

    private func acquireHistory() async throws {
        let explicitTarget = didSelectTarget ? record.selectedTarget : nil
        record = record.mergingLocal(history.load())
        if let synchronization {
            record = try await synchronization.acquire(local: record)
        }
        if let explicitTarget {
            record.selectedTarget = .init(sessionID: explicitTarget.sessionID, name: explicitTarget.name)
        }
    }

    public func stop(reason: String? = nil) async {
        guard phase != .closing else { return }
        voiceControllerLog.notice("voice conversation stopped: \(reason ?? "by the user", privacy: .public)")
        generation = UUID()
        phase = .closing
        audio.stop()
        inputContinuation?.finish()
        inputContinuation = nil
        audioTask?.cancel()
        idleTask?.cancel()
        syncTask?.cancel()
        leaseWatchTask?.cancel()
        await transport.close()
        sessionID = nil
        playbackActive = false
        level = 0
        awaitingVoiceResponse = false
        if pendingCount == 0 {
            waitingSince = nil
        }
        saveHistoryNow()
        await synchronization?.release(record)
        if Self.activeController == controllerID {
            Self.activeController = nil
        }
        phase = reason.map(Phase.failed) ?? .idle
    }

    var startupContext: String {
        let unfinished = record.requests.filter { request in !record.replies.contains { $0.requestID == request.id } }
        return "Gesprächsziel: \(targetName). "
            + "\(unfinished.count) ältere Aufträge haben noch keinen bestätigten Ausgang. "
            + "Nicht erneut ausführen; nach Status fragen. Unterbrechen der Stimme beendet keine Arbeitsaufträge."
    }
}
