import CompanionAPI
import Foundation
import Observation
import VoiceConversationAPI

/// Everything the Mac mirrors in one tick, assembled by the app from its own state.
public struct CompanionMacSnapshot: Sendable {
    public let macName: String
    public let appBuild: String
    public let sessions: [CompanionSessionSnapshot]
    public let orchestrator: CompanionOrchestratorSnapshot?
    public let questions: [CompanionQuestion]
    public let chat: [CompanionChatMessage]
    public let inbox: [CompanionInboxEvent]

    public init(
        macName: String, appBuild: String, sessions: [CompanionSessionSnapshot],
        orchestrator: CompanionOrchestratorSnapshot?, questions: [CompanionQuestion], chat: [CompanionChatMessage],
        inbox: [CompanionInboxEvent] = [],
    ) {
        self.macName = macName
        self.appBuild = appBuild
        self.sessions = sessions
        self.orchestrator = orchestrator
        self.questions = questions
        self.chat = CompanionBridge.mirroredChat(chat)
        self.inbox = Array(inbox.prefix(200))
    }
}

/// Runs a command through the app's existing paths; nil means it was carried out.
public typealias CompanionCommandExecutor = @MainActor (CompanionCommand) async -> CompanionCommandResult.Reason?
public typealias CompanionVoiceExecutor = @MainActor (VoiceBackendRequest) async -> VoiceBackendReply

/// Mirrors the Mac to the iPhone and carries out the iPhone's confirmed commands exactly once.
/// Uploads only what changed; the iPhone judges freshness by the heartbeat alone.
@MainActor
@Observable
public final class CompanionBridge {
    public private(set) var lastSync: Date?
    public internal(set) var lastError: String?
    public internal(set) var handledCommands = 0

    @ObservationIgnored let transport: CompanionTransport
    /// The web dashboard's address for the heartbeat (ADR 0064); the app sets it from its settings.
    @ObservationIgnored public var dashboardURL: String?
    /// Whether a milestone may ring on the iPhone; the app binds it to its notification switch (TC#127).
    @ObservationIgnored public var ringsPhone: () -> Bool = { true }
    @ObservationIgnored let protection: CompanionBridgeProtection?
    @ObservationIgnored var ledger: CompanionCommandLedger
    @ObservationIgnored var voiceLedger: CompanionVoiceLedger
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored var isPrepared = false
    @ObservationIgnored var uploaded: [String: Data] = [:]
    @ObservationIgnored var pacing = CompanionMirrorPacing()
    @ObservationIgnored var mirrorLedger: CompanionMirrorLedger
    @ObservationIgnored var trackCounts: [String: Int] = [:]
    /// Records that only aged and were due at the last pass (TC#33: must stay near one pass).
    @ObservationIgnored var agedBacklog = 0
    @ObservationIgnored var receiveResumesAt = Date.distantPast
    @ObservationIgnored var sessionPayloadCache = CompanionSessionPayloadCache()
    @ObservationIgnored var uploading: [String: Data] = [:]
    /// How many records of a kind one CloudKit write carries now, and its clean writes since (`saveUploads`).
    @ObservationIgnored var uploadBatching: [CompanionItemKind: (limit: Int, successes: Int)] = [:]
    /// Records CloudKit refused alone: they go last, so one cannot hold every later record (`saveUploads`).
    @ObservationIgnored var refusedUploads: Set<String> = []
    /// How often a record was refused alone in a row, and what the mirror last failed with.
    @ObservationIgnored var refusedAlone: [String: Int] = [:]
    @ObservationIgnored var lastPublishFailure: Error?
    @ObservationIgnored var lastHeartbeat = Date.distantPast
    @ObservationIgnored var lastLevel: CompanionAccessLevel?
    @ObservationIgnored var isPublishingHeartbeat = false
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored var isReceiving = false
    @ObservationIgnored private var syncWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var fastPublishCount = 0
    @ObservationIgnored var fastPublishWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var voiceJobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var commandJobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var commandDetails: [UUID: String] = [:]
    @ObservationIgnored var commandReceipts: [UUID: CompanionCommandReceipt] = [:]
    @ObservationIgnored var fileReplies: [UUID: CompanionPendingFileReply] = [:]
    @ObservationIgnored var waitingCommands = Set<UUID>()
    @ObservationIgnored var wakingQuestions = Set<String>()
    @ObservationIgnored var commandFlushJob: Task<Void, Never>?
    @ObservationIgnored var commandFlushRequested = false
    @ObservationIgnored var voiceFlushJob: Task<Void, Never>?
    @ObservationIgnored var voiceFlushRequested = false
    @ObservationIgnored var connectionGeneration = UUID()
    @ObservationIgnored var isDisconnecting = false
    @ObservationIgnored let orphanSweep = CompanionOrphanSweep()
    /// The iPhone's presence lease and the receipts of its commands (`CompanionPhoneLink`, TC#59).
    @ObservationIgnored var phoneLink: CompanionPhoneLink
    /// The iPhone zone's change token (`CompanionChangeTokenStore`).
    @ObservationIgnored let changeTokens: CompanionChangeTokenStore

    /// `redactSecrets` takes keys, tokens and passwords out of the iPhone's conversation turns before
    /// the Mac stores them (the app passes its `SensitiveValueRedactor`); the default keeps them.
    public init(
        transport: CompanionTransport, defaults: UserDefaults = .standard,
        protection: CompanionBridgeProtection? = nil, changeTokens: CompanionChangeTokenStore = .memory(),
        redactSecrets: @escaping @Sendable (String) -> String = { $0 },
    ) {
        self.transport = transport
        self.changeTokens = changeTokens
        self.protection = protection
        self.defaults = defaults
        ledger = CompanionCommandLedger(defaults: defaults)
        voiceLedger = CompanionVoiceLedger(defaults: defaults, redact: redactSecrets)
        mirrorLedger = CompanionMirrorLedger(defaults: defaults)
        phoneLink = CompanionPhoneLink(defaults: defaults)
        Self.markProcessStart()
    }

    /// One tick: receive commands, then publish changes. Neither direction blocks the other on error.
    /// `receives` false: `receive` runs on its own slot.
    public func sync(
        _ snapshot: CompanionMacSnapshot, level: CompanionAccessLevel, now: Date = Date(),
        receives: Bool = true,
        execute: @escaping CompanionCommandExecutor,
        executeVoice: CompanionVoiceExecutor? = nil,
        executeBound: CompanionCommandExecutor? = nil,
    ) async {
        guard level != .off, !isSyncing, !isDisconnecting else { return }
        isSyncing = true
        defer {
            isSyncing = false
            syncWaiters.forEach { $0.resume() }
            syncWaiters.removeAll()
        }
        let generation = connectionGeneration
        do {
            if !isPrepared {
                try await transport.prepare(subscriptions: [.silent(.phone)])
                isPrepared = true
            }
            guard generation == connectionGeneration else { return }
            let receiveError = receives ? await receiveCommands(
                level: level, now: now, execute: execute, executeVoice: executeVoice, executeBound: executeBound,
            ) : nil
            guard generation == connectionGeneration else { return }
            let omittedOrchestrator = try await publish(snapshot, level: level, now: now)
            guard generation == connectionGeneration else { return }
            scheduleVoiceFlush()
            scheduleCommandFlush()
            if let receiveError {
                throw receiveError
            }
            guard !omittedOrchestrator else {
                let failure = CompanionPublicationFailure.oversized(kind: .orchestrator)
                lastError = failure.localizedDescription
                logFailure(failure, phase: "orchestrator omitted")
                return
            }
            lastSync = now
            lastError = nil
        } catch {
            if generation == connectionGeneration {
                lastError = error.localizedDescription
                logFailure(error, phase: "sync")
            }
        }
    }

    /// Revokes secure authority before cancellation; authenticated cloud history and receipts remain.
    public func disconnect() async {
        guard !isDisconnecting else { return }
        isDisconnecting = true
        revokeAndCancelRemoteJobs()
        orphanSweep.reset()
        await voiceFlushJob?.value
        await commandFlushJob?.value
        if isSyncing {
            await withCheckedContinuation { continuation in syncWaiters.append(continuation) }
        }
        if fastPublishCount > 0 {
            await withCheckedContinuation { continuation in fastPublishWaiters.append(continuation) }
        }
        if protection == nil {
            do { try await transport.removeZones(CompanionZone.allCases); lastError = nil }
            catch { lastError = error.localizedDescription }
        }
        uploaded = [:]
        mirrorLedger.removeAll(from: defaults)
        pacing = CompanionMirrorPacing()
        sessionPayloadCache.removeAll()
        isPrepared = false
        lastHeartbeat = .distantPast
        changeTokens.save(nil)
        // The zones are gone: an old inventory token and its records would describe zones that no longer exist.
        CompanionZone.allCases.forEach { defaults.removeObject(forKey: CompanionInventoryCache.key($0)) }
        if protection == nil {
            voiceLedger.sealAfterDisconnect()
            ledger.sealAfterDisconnect()
        }
        voiceFlushRequested = false
        commandFlushRequested = false
        isDisconnecting = false
    }
}
