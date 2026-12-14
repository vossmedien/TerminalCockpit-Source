import CompanionAPI
import Foundation

/// A command is recorded before dispatch. An unfinished entry after a restart has an uncertain
/// outcome and must never be dispatched again under the same command ID.
/// Authenticated entries bind the original wire digest, not a re-encoding of the stored command.
/// Entries without authentication remain legacy receipts and cannot adopt a new authenticated request.
struct CompanionCommandLedger {
    struct Authentication: Codable, Equatable {
        let payloadDigest: Data
        let pairID: UUID
        let epoch: UInt64
        let senderID: UUID
        let recipientID: UUID

        init(_ source: CompanionPayloadAuthentication) {
            payloadDigest = source.payloadDigest
            pairID = source.pairID
            epoch = source.epoch
            senderID = source.senderID
            recipientID = source.recipientID
        }
    }

    struct Entry: Codable {
        let command: CompanionCommand
        let recordedAt: Date
        var result: CompanionCommandResult?
        var published = false
        var requestRemoved = false
        var authentication: Authentication?
        var restartUnknown: Bool?
        /// The chat's own reply says what became of this request; `interruptedChats` stops naming it.
        var interruptionNoted: Bool?
        /// A chat's actions began; only then a restart can have left an effect behind.
        var actionsStarted: Bool?

        /// Its effects are the Mac's own to run; a bound or project chat reaches a native session.
        var isGlobalChat: Bool {
            command.action == .chat && command.targetBinding == nil && command.projectRequest == nil
        }
    }

    enum Begin {
        case started
        case existing
        case legacy
        case conflicting
        case unavailable
    }

    enum Pending {
        case publish(CompanionCommandResult)
        case removeRequest(UUID)
    }

    static let key = "cockpit.companion.command-entries.v2"
    static let compatibleKey = "cockpit.companion.command-entries"
    private static let legacyKey = "cockpit.companion.handled-commands"
    private let defaults: UserDefaults
    private var entries: [UUID: Entry]
    private var legacyHandled: [UUID: Date]
    let isHealthy: Bool

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.key)
        let compatible = defaults.data(forKey: Self.compatibleKey)
        let decoded = saved.flatMap { try? JSONDecoder().decode([UUID: Entry].self, from: $0) }
        let oldEntries = compatible.flatMap { try? JSONDecoder().decode([UUID: Entry].self, from: $0) }
        let oldObject = defaults.dictionary(forKey: Self.legacyKey)
        let old = oldObject as? [String: Double]
        let merged = Self.compatibleEntries(decoded ?? [:], oldEntries ?? [:])
        isHealthy = (saved == nil || decoded != nil) && (compatible == nil || oldEntries != nil)
            && (oldObject == nil || old != nil) && merged != nil
        // Include original commands recorded by a rollback host; never overwrite the newer receipt.
        entries = merged ?? decoded ?? oldEntries ?? [:]
        legacyHandled = Dictionary(uniqueKeysWithValues: (old ?? [:]).compactMap { key, value in
            UUID(uuidString: key).map { ($0, Date(timeIntervalSince1970: value)) }
        })
    }

    mutating func begin(
        _ command: CompanionCommand, now: Date, authentication: CompanionPayloadAuthentication? = nil,
    ) -> Begin {
        guard isHealthy else { return .unavailable }
        if let authentication, authentication.requestID != command.commandID {
            return .conflicting
        }
        if let existing = entries[command.commandID] {
            if existing.authentication == nil, authentication != nil {
                return .legacy
            }
            return Self.sameCommand(existing.command, command)
                && existing.authentication == authentication.map(Authentication.init) ? .existing : .conflicting
        }
        if legacyHandled[command.commandID] != nil {
            return .legacy
        }
        // The ledger lives in UserDefaults; a picture of up to 600 KB must not go there.
        entries[command.commandID] = Entry(
            command: command.withoutImage(), recordedAt: now, authentication: authentication.map(Authentication.init),
        )
        guard save() else {
            entries[command.commandID] = nil
            return .unavailable
        }
        return .started
    }

    mutating func finish(_ result: CompanionCommandResult) {
        guard var entry = entries[result.commandID], entry.result == nil,
              result.matches(entry.command) else { return }
        entry.result = result
        entries[result.commandID] = entry
        _ = save()
    }

    enum Revision {
        case revised
        /// The command still runs; its first result is not in yet.
        case notFinished
        /// No such command, or its result is final.
        case final
    }

    /// Reconciles waiting and unresolved native receipts, preserving the admitted operation's identity.
    mutating func revise(_ result: CompanionCommandResult) -> Revision {
        guard var entry = entries[result.commandID] else { return .final }
        guard result.matches(entry.command) else { return .final }
        guard let current = entry.result else { return .notFinished }
        let originalBound = entry.command.targetBinding != nil
            && result.receipt?.intentID == entry.command.commandID.uuidString
        let originalProject = entry.command.projectRequest.map { result.receipt?.projectRequest == $0 } == true
        let restartRead = entry.restartUnknown == true && current.receipt == nil
            && result.receipt?.nativeReceiptID?.isEmpty == false && (originalBound || originalProject)
        guard current.waitsForFreeInput == true || current.receipt?.isUnresolved == true || restartRead
        else { return .final }
        if let original = current.receipt,
           result.receipt?.preservesIdentity(of: original) != true {
            return .notFinished
        }
        entry.result = result
        entry.published = false
        entries[result.commandID] = entry
        _ = save()
        return .revised
    }

    mutating func nextPending(excluding active: Set<UUID>) -> Pending? {
        guard isHealthy else { return nil }
        for id in entries.keys.sorted(by: {
            (entries[$0]?.recordedAt ?? .distantPast) < (entries[$1]?.recordedAt ?? .distantPast)
        }) {
            // A revised result goes out again after its request is gone (`revise`).
            guard let entry = entries[id], !active.contains(id), !(entry.published && entry.requestRemoved)
            else { continue }
            if entry.result == nil {
                entries[id]?.restartUnknown = true
                finish(Self.restartResult(id, entry: entry))
            }
            guard let result = entries[id]?.result else { continue }
            return entry.published ? .removeRequest(id) : .publish(result)
        }
        return nil
    }

    /// Only the result that went out counts: one revised meanwhile goes out as well.
    mutating func markPublished(_ result: CompanionCommandResult) {
        guard entries[result.commandID]?.result == result else { return }
        entries[result.commandID]?.published = true
        _ = save()
    }

    /// The question a command answered, so its refusal can wake the iPhone (`wakePhone`).
    func questionID(of commandID: UUID) -> String? {
        entries[commandID]?.command.questionID
    }

    func targetBinding(of commandID: UUID) -> CompanionSessionBinding? {
        entries[commandID]?.command.targetBinding
    }

    func projectRequest(of commandID: UUID) -> CompanionProjectChatRequest? {
        entries[commandID]?.command.projectRequest
    }

    /// The already recorded receipt, without settling or granting another dispatch.
    func receipt(of commandID: UUID) -> CompanionCommandReceipt? {
        guard isHealthy else { return nil }
        return entries[commandID]?.result?.receipt
    }

    /// Returns only the original authenticated command already waiting for input; never dispatches it.
    func waitingCommand(_ id: UUID, authentication: CompanionPayloadAuthentication) -> CompanionCommand? {
        guard isHealthy, authentication.requestID == id, let entry = entries[id],
              entry.authentication == Authentication(authentication), entry.result?.waitsForFreeInput == true
        else { return nil }
        return entry.command
    }

    mutating func markRequestRemoved(_ id: UUID) {
        entries[id]?.requestRemoved = true
        _ = save()
    }

    mutating func sealAfterDisconnect() {
        for id in entries.keys {
            entries[id]?.published = true
            entries[id]?.requestRemoved = true
        }
        _ = save()
    }

    func expiredResultNames(now: Date) -> [String] {
        let cutoff = now.addingTimeInterval(-CompanionCommandResult.retention)
        let expired = entries.filter {
            $0.value.recordedAt < cutoff && $0.value.published && $0.value.requestRemoved
        }.map(\.key) + legacyHandled.filter { $0.value < cutoff }.map(\.key)
        return expired.map { "\(CompanionItemKind.commandResult.rawValue).\($0.uuidString)" }
    }

    mutating func forgetExpired(now: Date) {
        let cutoff = now.addingTimeInterval(-CompanionCommandResult.retention)
        entries = entries.filter {
            $0.value.recordedAt >= cutoff || !$0.value.published || !$0.value.requestRemoved
        }
        legacyHandled = legacyHandled.filter { $0.value >= cutoff }
        _ = save()
    }

    private func save() -> Bool {
        // One ledger, two format views. A rollback retains old-opcode tombstones without new enum values.
        let compatible = entries.filter(\.value.command.isLegacyStorageCompatible)
        guard let data = try? JSONEncoder().encode(entries),
              let oldData = try? JSONEncoder().encode(compatible) else { return false }
        defaults.set(Self.legacyTombstones(legacyHandled, entries: entries), forKey: Self.legacyKey)
        defaults.set(data, forKey: Self.key)
        defaults.set(oldData, forKey: Self.compatibleKey)
        return true
    }
}

extension CompanionCommandLedger {
    /// A global chat that started nothing is the one command with a clear status after a restart:
    /// its queue lived in memory and only the phone's user can authorize it again, so it ends as a
    /// failure the phone can resend. Everything else keeps "unclear": it may have acted, and a repeat
    /// under a new command ID would act twice.
    private static func restartResult(_ id: UUID, entry: Entry) -> CompanionCommandResult {
        let command = entry.command
        let closed = entry.isGlobalChat && entry.actionsStarted != true
        let detail = closed ? CompanionCommandResult.chatInterruptedDetail
            : entry.isGlobalChat ? CompanionCommandResult.chatEffectUnclearDetail
            : "Ausgang nach Neustart ungeklärt; der frühere Befehl wird nicht erneut ausgeführt."
        return .init(
            commandID: id, outcome: .rejected, reason: closed ? .failed : .alreadyProcessed, handledAt: Date(),
            detail: detail, targetBinding: command.targetBinding, projectRequest: command.projectRequest,
        )
    }

    /// Before a chat's first action: from here on a restart cannot call it unanswered and resendable.
    mutating func noteActionsStarted(of id: UUID) {
        entries[id]?.actionsStarted = true
        _ = save()
    }

    /// Chats a restart closed whose reply is not in the conversation yet, with the words for it. One
    /// a former version closed keeps its receipt: nothing recorded says it started nothing.
    func interruptedChats() -> [(id: UUID, status: String)] {
        entries.filter {
            $0.value.isGlobalChat && $0.value.restartUnknown == true && $0.value.result != nil
                && $0.value.interruptionNoted != true
        }.sorted { $0.value.recordedAt < $1.value.recordedAt }.map { id, entry in
            let closed = entry.result?.reason == .failed
            let status = closed ? CompanionCommandResult.chatInterruptedDetail
                : CompanionCommandResult.chatEffectUnclearDetail
            return (id, status)
        }
    }

    mutating func noteInterruption(of id: UUID) {
        entries[id]?.interruptionNoted = true
        _ = save()
    }
}

extension CompanionCommandLedger {
    /// Read-only original repair claims. Reading never consumes, reconciles or dispatches them.
    func repairEntries(now: Date) -> [Entry] {
        guard isHealthy else { return [] }
        return entries.values.filter {
            $0.authentication != nil && $0.command.action == .repairSession
                && $0.command.repairRequest != nil && $0.command.targetBinding?.isValid == true
                && $0.recordedAt.timeIntervalSince1970.isFinite && $0.recordedAt <= now
                && $0.recordedAt >= now.addingTimeInterval(-CompanionCommandResult.retention)
        }.sorted {
            ($0.recordedAt, $0.command.commandID.uuidString) > ($1.recordedAt, $1.command.commandID.uuidString)
        }
    }
}
