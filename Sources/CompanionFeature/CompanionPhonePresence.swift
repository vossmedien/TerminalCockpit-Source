import CompanionAPI
import Foundation

/// What one read of the iPhone's zone found, for the Mac's read cadence (`CockpitCompanionReceivePacer`).
public struct CompanionReceiveReport: Equatable, Sendable {
    /// Commands this read admitted for the first time (a command ID already in the ledger counts not).
    public var admittedCommands = 0
    /// Until when the phone's presence lease holds, in Mac time; nil when it is not in front.
    public var presentUntil: Date?
    /// CloudKit refused for load (6, 7, 23 or a Retry-After): how long it asked to wait, 0 when it named
    /// no time. Nil when nothing was refused.
    public var refusedFor: TimeInterval?

    public init(admittedCommands: Int = 0, presentUntil: Date? = nil, refusedFor: TimeInterval? = nil) {
        self.admittedCommands = admittedCommands
        self.presentUntil = presentUntil
        self.refusedFor = refusedFor
    }
}

/// The iPhone apart from its commands (TC#59): its presence lease and the receipts of the commands this
/// process read. It grants nothing; the sender check and the ledger stay the only authority over a command.
struct CompanionPhoneLink {
    static let presenceKey = "cockpit.companion.phone-presence"
    /// Receipt names whose removal CloudKit refused; tried again with the next expiry.
    static let removalsKey = "cockpit.companion.receipt-removals"
    /// A lease whose `sentAt` lies further from the Mac's clock is old or from a wrong clock and is ignored.
    static let maximumSkew: TimeInterval = 300
    /// A phone that wrote no lease for this long counts as one that writes none (an older app).
    static let announcementLifetime: TimeInterval = 7 * 24 * 60 * 60

    struct Notice {
        let action: CompanionCommand.Action
        let sessionID: UUID?
    }

    /// The last report `settleWaitingCommand` revised a waiting command with.
    struct Settled: Equatable {
        let reason: CompanionCommandResult.Reason?
        let detail: String?
        let receipt: CompanionCommandReceipt?
        let waitsForFreeInput: Bool?
    }

    private let defaults: UserDefaults
    private(set) var presentUntil: Date?
    private(set) var announcedAt: Date?
    private(set) var admitted = 0
    var receipts: [UUID: CompanionDeliveryReceipt] = [:]
    var unsaved: Set<UUID> = []
    var notices: [UUID: Notice] = [:]
    var wakes: [String: CompanionEnvelope] = [:]
    var woken: Set<UUID> = []
    var settled: [UUID: Settled] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.presenceKey) as? [String: Double] ?? [:]
        presentUntil = stored["presentUntil"].map(Date.init(timeIntervalSince1970:))
        announcedAt = stored["announcedAt"].map(Date.init(timeIntervalSince1970:))
        removals = Set(defaults.stringArray(forKey: Self.removalsKey) ?? [])
    }

    private(set) var removals: Set<String>

    mutating func setRemovals(_ names: Set<String>) {
        removals = names
        if names.isEmpty {
            defaults.removeObject(forKey: Self.removalsKey)
        } else {
            defaults.set(names.sorted(), forKey: Self.removalsKey)
        }
    }

    func isPresent(at now: Date) -> Bool {
        presentUntil.map { now < $0 } ?? false
    }

    /// The phone writes leases at all: only then does an expired lease mean it is in the background.
    func isAnnounced(at now: Date) -> Bool {
        announcedAt.map { now.timeIntervalSince($0) < Self.announcementLifetime } ?? false
    }

    /// Mac time decides: at most `maximumLease` from this read, whatever the phone's clock says.
    mutating func note(_ presence: CompanionPhonePresence, observedAt now: Date) {
        guard abs(now.timeIntervalSince(presence.sentAt)) <= Self.maximumSkew else { return }
        announcedAt = now
        if presence.state == .background {
            presentUntil = nil
        } else {
            let lease = min(
                max(presence.expiresAt.timeIntervalSince(presence.sentAt), 0),
                CompanionPhonePresence.maximumLease,
            )
            presentUntil = now.addingTimeInterval(lease)
        }
        var stored: [String: Double] = ["announcedAt": now.timeIntervalSince1970]
        stored["presentUntil"] = presentUntil?.timeIntervalSince1970
        defaults.set(stored, forKey: Self.presenceKey)
    }

    /// The first read of a command; a command ID read before gets no second receipt.
    mutating func noteRead(_ command: CompanionCommand, at now: Date) {
        guard receipts[command.commandID] == nil else { return }
        admitted += 1
        receipts[command.commandID] = .init(commandID: command.commandID, stage: .read, macReadAt: now, updatedAt: now)
        notices[command.commandID] = .init(
            action: command.action, sessionID: command.targetBinding?.sessionID ?? command.sessionID,
        )
        unsaved.insert(command.commandID)
    }

    /// Moves a read command's receipt on to its result's stage; returns the receipt when it changed.
    /// `alreadyProcessed` is no refusal: it may have run, or ran before (`unclear`).
    @discardableResult
    mutating func noteResult(_ result: CompanionCommandResult, at now: Date) -> CompanionDeliveryReceipt? {
        guard let current = receipts[result.commandID] else { return nil }
        let stage: CompanionDeliveryReceipt.Stage = result.waitsForFreeInput == true ? .waiting
            : result.outcome == .executed ? .delivered
            : result.reason == .alreadyProcessed ? .unclear : .rejected
        guard stage != current.stage else { return nil }
        let receipt = CompanionDeliveryReceipt(
            commandID: result.commandID, stage: stage, macReadAt: current.macReadAt,
            sessionDeliveredAt: stage == .delivered ? result.handledAt : nil,
            reason: stage == .rejected || stage == .unclear ? result.reason : nil, updatedAt: now,
        )
        receipts[result.commandID] = receipt
        unsaved.insert(result.commandID)
        return receipt
    }

    /// Only what is unchanged since it was taken counts as saved; a later stage goes out next time.
    mutating func markSaved(_ items: [CompanionEnvelope]) {
        for item in items {
            switch item.kind {
            case .deliveryReceipt:
                guard let id = UUID(uuidString: item.id),
                      let saved = try? item.decode(CompanionDeliveryReceipt.self),
                      saved == receipts[id] else { continue }
                unsaved.remove(id)
            default:
                wakes[item.recordName] = nil
            }
        }
    }

    var pendingItems: [CompanionEnvelope] {
        unsaved.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
            receipts[id].flatMap { try? CompanionEnvelope.encode($0, updatedAt: $0.updatedAt) }
        } + wakes.keys.sorted().compactMap { wakes[$0] }
    }

    mutating func forget(_ ids: [UUID]) {
        for id in ids {
            receipts[id] = nil
            unsaved.remove(id)
            notices[id] = nil
            woken.remove(id)
            settled[id] = nil
        }
    }
}

extension CompanionBridge {
    /// The phone's lease rides in the command zone's changes; only one the paired phone sealed counts
    /// (a local encoding only where no protection is configured, as in tests).
    func notePresence(_ items: [CompanionEnvelope], now: Date) {
        for envelope in items where envelope.kind == .phonePresence {
            switch envelope.origin {
            case .authenticated: break
            case .locallyEncoded where protection == nil: break
            default: continue
            }
            guard let presence = try? envelope.decode(CompanionPhonePresence.self) else { continue }
            phoneLink.note(presence, observedAt: now)
        }
    }

    /// Receipts and notices in one write; a refusal keeps them for a later flush and never holds a
    /// result back. Returns false when CloudKit refused them.
    @discardableResult
    func flushPhoneLink(generation: UUID) async -> Bool {
        let items = phoneLink.pendingItems
        guard !items.isEmpty, generation == connectionGeneration, !isDisconnecting else { return true }
        do {
            try await transport.save(items)
            if generation == connectionGeneration, !isDisconnecting {
                phoneLink.markSaved(items)
            }
            return true
        } catch {
            logFailure(error, phase: "receipts")
            return false
        }
    }

    /// Receipts go with the results they belong to, after the same retention. A refusal must not hold
    /// the results' own expiry back; the names stay in `defaults` and go with the next expiry.
    func removeExpiredReceipts(_ expiredResultNames: [String]) async {
        let prefix = "\(CompanionItemKind.commandResult.rawValue)."
        let ids = expiredResultNames.compactMap { UUID(uuidString: String($0.dropFirst(prefix.count))) }
        phoneLink.forget(ids)
        let names = phoneLink.removals
            .union(ids.map { "\(CompanionItemKind.deliveryReceipt.rawValue).\($0.uuidString)" })
        guard !names.isEmpty else { return }
        do {
            try await transport.delete(recordNames: names.sorted(), in: .receipts)
            phoneLink.setRemovals([])
        } catch {
            logFailure(error, phase: "receipts removal")
            phoneLink.setRemovals(names)
        }
    }

    /// A visible notice for a final receipt while the phone is not in front: only for a phone that writes
    /// leases (an older app would get one for every command), only for words the user sent, once per command.
    /// An unclear outcome rings not: it may have run. The phone opens a milestone's session, so a command
    /// without one (a global chat) gets no notice; a first lead message takes the session its receipt names.
    func queueReceiptNotice(for result: CompanionCommandResult, now: Date) {
        let id = result.commandID
        guard ringsPhone(),
              let receipt = phoneLink.receipts[id], receipt.stage == .delivered || receipt.stage == .rejected,
              let notice = phoneLink.notices[id], Self.noticeActions.contains(notice.action),
              let sessionID = notice.sessionID ?? result.receipt?.binding.sessionID,
              phoneLink.isAnnounced(at: now), !phoneLink.isPresent(at: now), !phoneLink.woken.contains(id)
        else { return }
        let delivered = receipt.stage == .delivered
        // iPhones decode the event as a closed list and show only title and body (`CockpitReplyFlags`).
        let milestone = CompanionMilestone(
            milestoneID: "receipt-\(id.uuidString)", event: .openSteps, sessionID: sessionID, project: "Cockpit",
            title: delivered ? Self.deliveredTitle : Self.rejectedTitle,
            body: delivered ? Self.deliveredBody : Self.rejectedBody, at: now,
        )
        guard let item = try? CompanionEnvelope.encode(milestone, updatedAt: now) else { return }
        phoneLink.woken.insert(id)
        phoneLink.wakes[item.recordName] = item
    }

    static let noticeActions: Set<CompanionCommand.Action> = [
        .projectChat, .instructSession, .instructBoundSession, .answerQuestion, .chooseOption,
        .approveDelegation, .declineDelegation,
    ]
    static let deliveredTitle = String(localized: "Zugestellt", bundle: .main)
    static let rejectedTitle = String(localized: "Nicht zugestellt", bundle: .main)
    static let deliveredBody = String(localized: "Deine Nachricht ist an die Session übergeben.", bundle: .main)
    static let rejectedBody = String(localized: "Der Mac hat deine Nachricht nicht ausgeführt.", bundle: .main)
}
