import CompanionAPI
import CoreDomain
import Foundation
import Observation

/// The device grants of iPhone instructions that may follow a new project lead, by the intent that
/// carries them now (the original command, then each copy). The live permit ends with the hand-over
/// and with every restart; this durable record does not, so a copy is typed only while the device
/// still stands behind it, and a revocation seen once stays recorded across restarts.
@MainActor
final class CockpitForwardedDeviceGrants {
    static let shared = CockpitForwardedDeviceGrants()
    static let key = "cockpit.companion.forwarded-device-grants"

    private let defaults: UserDefaults
    private(set) var grants: [String: CompanionDeviceGrantReference]
    private var watching = false
    /// The device facts every check reads; durable state only (`CompanionDeviceFacts.live`).
    var facts: @MainActor () -> CompanionDeviceFacts = { .live }

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        grants = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: CompanionDeviceGrantReference].self, from: $0) } ?? [:]
    }

    func grant(for intentID: String) -> CompanionDeviceGrantReference? {
        grants[intentID]
    }

    /// The first record wins: a repeated admission or hand-over never replaces a recorded revocation.
    func record(_ grant: CompanionDeviceGrantReference, for intentID: String) {
        guard grants[intentID] == nil else { return }
        grants[intentID] = grant
        save()
    }

    /// At admission (`CockpitCompanionQueuedInstructions.watch`): an iPhone message to a project lead
    /// keeps its device grant, so a copy that follows a new lead is still checked after the live permit.
    func recordAdmission(_ commandID: UUID, now: Date) {
        let intent = commandID.uuidString
        guard let receipt = NativeInstructionJournal.shared.records[intent]?.receipt,
              receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope,
              receipt.projectLead != nil,
              let grant = CockpitCompanionExecutionRegistry.operation(for: intent)?.deviceGrantReference(now: now)
        else { return }
        record(grant, for: intent)
    }

    /// The copy carries the same grant, a recorded revocation included. Called before the old intent closes.
    func carry(from source: String, to next: String) {
        guard let grant = grants[source], grants[next] == nil else { return }
        grants[next] = grant
        save()
    }

    /// Records the reason on disk before returning; a later level or pair cannot lift it. It holds for
    /// every intent that carries the same command's grant, so no carried copy stays valid beside it.
    func refuse(_ intentID: String, reason: String) {
        guard let command = grants[intentID]?.commandID else { return }
        var changed = false
        for (key, grant) in grants where grant.commandID == command && grant.revocation == nil {
            grants[key]?.revocation = reason
            changed = true
        }
        if changed {
            save()
        }
    }

    /// True once per refused copy: the Mac says it visibly exactly once.
    func takeAnnouncement(_ intentID: String) -> Bool {
        guard var grant = grants[intentID], grant.revocation != nil, !grant.announced else { return false }
        grant.announced = true
        grants[intentID] = grant
        save()
        return true
    }

    func forget(_ intentID: String) {
        guard grants.removeValue(forKey: intentID) != nil else { return }
        save()
    }

    /// Every grant the device facts revoke now is marked durably. Unclear reads mark nothing.
    func noteRevocations(_ facts: CompanionDeviceFacts) {
        for (intentID, grant) in grants where grant.revocation == nil {
            if case let .revoked(reason) = grant.standing(facts) {
                refuse(intentID, reason: reason)
            }
        }
    }

    func removeAll(where drop: (String, CompanionDeviceGrantReference) -> Bool) {
        let kept = grants.filter { !drop($0.key, $0.value) }
        guard kept.count != grants.count else { return }
        grants = kept
        save()
    }

    /// A lowered level, a re-pairing or a global STOP is recorded the moment it happens, so lifting it
    /// again later (or before a restart) does not revive a copy admitted under the earlier grant.
    func watchRevocations() {
        guard !watching else { return }
        watching = true
        noteRevocations(facts())
        Self.observeRevocations()
    }

    private static func observeRevocations() {
        withObservationTracking {
            _ = CockpitCompanion.shared.level
            _ = CockpitCompanion.shared.isPairing
            _ = CockpitGlobalStopPolicy.shared.isStopped
        } onChange: {
            Task { @MainActor in
                let grants = CockpitForwardedDeviceGrants.shared
                grants.noteRevocations(grants.facts())
                observeRevocations()
            }
        }
    }

    private func save() {
        if grants.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(grants) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

extension CockpitRootView {
    /// Nil for anything that is no device copy. A copy whose device withdrew the grant is refused and
    /// the refusal recorded; an unreadable pair store holds it. A restart alone changes nothing here.
    static func deviceCopyStanding(
        _ intentID: String, store: CockpitForwardedDeviceGrants, facts: CompanionDeviceFacts,
    ) -> CompanionDeviceGrantStanding? {
        guard let grant = store.grant(for: intentID) else { return nil }
        let standing = grant.standing(facts)
        if case let .revoked(reason) = standing {
            store.refuse(intentID, reason: reason)
        }
        return standing
    }

    /// The last check before a copy at the new lead is typed, on every lane (typed, channel, native turn),
    /// and before the start request of a lead the copy started.
    func forwardedDeviceCopyReadiness(_ receipt: NativeInstructionReceipt) -> NativeInstructionReadiness? {
        guard [ProjectLeadBinding.userInstructionScope, ProjectLeadAssignment.instructionScope]
            .contains(receipt.authorizationScope) else { return nil }
        let store = CockpitForwardedDeviceGrants.shared
        switch Self.deviceCopyStanding(receipt.intentID, store: store, facts: store.facts()) {
        case nil, .holds?:
            return nil
        case .unclear?:
            return .wait(String(localized: "Die Gerätefreigabe wird noch geprüft.", bundle: .main))
        case let .revoked(reason)?:
            announceRefusedDeviceCopy(receipt.intentID)
            return .reject(reason)
        }
    }

    /// The hand-over keeps the device's grant with the copy. A device command whose grant was never
    /// recorded cannot be proven any more, so its copy is refused instead of typed unchecked.
    func carryDeviceGrant(_ receipt: NativeInstructionReceipt, to next: UUID) {
        let store = CockpitForwardedDeviceGrants.shared
        let intent = receipt.intentID
        if receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope,
           store.grant(for: intent) == nil, let command = UUID(uuidString: intent) {
            let grant = CockpitCompanionExecutionRegistry.operation(for: intent)?.deviceGrantReference()
                ?? .unproven(command)
            store.record(grant, for: intent)
        }
        store.carry(from: intent, to: next.uuidString)
    }

    /// The Mac's visible word for a copy that was not typed; the phone hears it under the receipt it watches.
    func announceRefusedDeviceCopy(_ intentID: String) {
        let store = CockpitForwardedDeviceGrants.shared
        guard let reason = store.grant(for: intentID)?.revocation, store.takeAnnouncement(intentID) else { return }
        CockpitOrchestrationLog.logger.notice("device copy \(intentID, privacy: .public) refused before typing")
        let text = String(
            localized: "Eine Nachricht vom iPhone ging nicht an den Projekt-Lead: \(reason)", bundle: .main,
        )
        Task { await orchestration?.noteForUser(text) }
    }

    /// The phone's final word for a refused copy, once the copy is closed (rejected or never handed to a lead).
    func settleRefusedDeviceCopy(_ commandID: UUID, receipt: UUID) -> Bool {
        let store = CockpitForwardedDeviceGrants.shared
        let intent = receipt.uuidString
        guard let reason = store.grant(for: intent)?.revocation else { return false }
        if let native = NativeInstructionJournal.shared.records[intent]?.receipt {
            // Only a copy: the original command at its own lead keeps its own receipt feedback.
            guard native.authorizationScope == ProjectLeadBinding.userInstructionScope,
                  native.phase == .rejected else { return false }
        } else if CockpitProjectLeadPendingMessages.shared.messages.contains(where: { $0.id == receipt }) {
            return false
        }
        guard CockpitCompanion.shared.bridge.settleWaitingCommand(commandID, reason: .notPermitted, detail: reason)
        else { return true }
        CockpitCompanionQueuedInstructions.forget(commandID)
        CockpitCompanionExecutionRegistry.release(commandID.uuidString)
        store.forget(intent)
        return true
    }

    /// Grants whose intent ended without a refusal still to report, and any older than two receipt lives.
    func pruneDeviceGrants(now: Date = Date()) {
        let journal = NativeInstructionJournal.shared
        let pending = Set(CockpitProjectLeadPendingMessages.shared.messages.map(\.id.uuidString))
        CockpitForwardedDeviceGrants.shared.removeAll { intent, grant in
            if now.timeIntervalSince(grant.admittedAt) > 2 * CockpitInstructionReceipts.lifetime {
                return !pending.contains(intent) && journal.records[intent]?.receipt.phase != .waiting
            }
            guard let phase = journal.records[intent]?.receipt.phase else { return false }
            return [.accepted, .resultSubmitted, .verified, .unknown, .failed].contains(phase)
                || (phase == .rejected && grant.revocation == nil)
        }
    }
}

extension CompanionDeviceGrantReference {
    /// No authentication left to ask the pair store about: refused from the start.
    static func unproven(_ commandID: UUID, now: Date = Date()) -> Self {
        .init(
            commandID: commandID, pairID: UUID(), epoch: 0, senderID: UUID(), recipientID: UUID(),
            payloadDigest: Data(), authorityGeneration: 0, requiredLevel: .steer, admittedAt: now,
            revocation: missingRefusal,
        )
    }
}
