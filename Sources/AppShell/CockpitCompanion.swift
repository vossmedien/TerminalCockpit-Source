import CloudKitCompanionAdapter
import CockpitInboxFeature
import CompanionAPI
import CompanionFeature
import CompanionSecurity
import Diagnostics
import Foundation
import Observation
import os

/// The iPhone companion on the Mac side (ADR 0022): off by default; once switched on, the
/// question loop mirrors the Cockpit every tick and carries out confirmed commands.
@MainActor
@Observable
final class CockpitCompanion {
    static let shared = CockpitCompanion()
    static let levelKey = "cockpit.companion.access-level"

    private(set) var level: CompanionAccessLevel
    @ObservationIgnored private let accessRevision = OSAllocatedUnfairLock(initialState: UUID())
    @ObservationIgnored var security = CloudKitCompanionSecuritySession.standardMac
    @ObservationIgnored var bridgeInstance: CompanionBridge?
    /// The bridge's transport: iCloud with the direct lane beside it (ADR 0064, point 8).
    @ObservationIgnored private(set) var laneTransport: CompanionLaneTransport?
    /// The primary window's "read the iPhone's commands now"; its loop sets it on every tick.
    @ObservationIgnored var onLaneArrival: (@MainActor () -> Void)?
    private(set) var isPairing = false
    /// Whether this Mac holds a confirmed pair. An unpaired Mac mirrors nothing, so it re-reads
    /// the keychain only on the backoff schedule instead of on every question-loop tick.
    private(set) var pairingState = CompanionPairingState.unknown
    @ObservationIgnored private var pairingRecheck = CompanionPairingRecheck()
    @ObservationIgnored private var isCheckingPairing = false
    @ObservationIgnored private var announcedMissingPair = false
    /// When each question was first seen, since the question center keeps no timestamp. Kept
    /// across restarts: the iPhone tells question instances apart by it, and a new time after a
    /// restart made it drop answers still on their way (review of 9cfad57).
    @ObservationIgnored private(set) var questionFirstSeen: [String: Date] = [:]
    /// Since when a known question is missing; it is forgotten only after `forgetAfter`.
    @ObservationIgnored private var questionGoneSince: [String: Date] = [:]
    static let firstSeenKey = "cockpit.companion.question-first-seen"
    static let forgetAfter: TimeInterval = 10 * 60

    private init() {
        level = UserDefaults.cockpit.string(forKey: Self.levelKey).flatMap(CompanionAccessLevel.init) ?? .off
        let stored = UserDefaults.cockpit.dictionary(forKey: Self.firstSeenKey) as? [String: Double] ?? [:]
        questionFirstSeen = stored.mapValues(Date.init(timeIntervalSince1970:))
    }

    var bridge: CompanionBridge {
        if let bridgeInstance {
            return bridgeInstance
        }
        let lane = CompanionLaneTransport(
            base: CloudKitCompanionTransport(
                protection: security?.protection ?? CloudKitCompanionSecuritySession.unavailableProtection,
            ), accepts: [.phone],
            onArrival: { _ in Task { @MainActor in CockpitCompanion.shared.onLaneArrival?() } },
        )
        let bridge = CompanionBridge(
            transport: lane, defaults: .cockpit, protection: .init(
                authorize: { [security] authentication in
                    guard let security else { throw CompanionPairingFailure.pairingRequired }
                    try security.authorize(authentication)
                }, revoke: { [security] in
                    guard let security else { throw CompanionPairingFailure.pairingRequired }
                    try security.revoke()
                },
            ), changeTokens: .keychain(), redactSecrets: { SensitiveValueRedactor().redactSecrets($0) },
        )
        bridge.ringsPhone = { CockpitNotificationTargets.reachesPhone() }
        bridgeInstance = bridge
        laneTransport = lane
        CockpitLeitstand.shared.attachCompanionLane()
        return bridge
    }

    /// The bridge only when it exists, so the settings never create CloudKit access while off.
    var existingBridge: CompanionBridge? {
        bridgeInstance
    }

    func setLevel(_ level: CompanionAccessLevel) {
        if self.level != level {
            accessRevision.withLock { $0 = UUID() }
            resetPairingState()
        }
        self.level = level
        UserDefaults.cockpit.set(level.rawValue, forKey: Self.levelKey)
    }

    /// Retains the admission generation across actor hops; lowering and restoring access
    /// never revives an already queued operation.
    func accessValidator() -> @Sendable () throws -> Void {
        let lock = accessRevision
        let expected = lock.withLock { $0 }
        return {
            guard lock.withLock({ $0 == expected }) else { throw CompanionEnvelopeFailure.invalidIdentity }
        }
    }

    /// Switches off and revokes existing authority; retained encrypted history is not erased.
    func disconnect() async {
        accessRevision.withLock { $0 = UUID() }
        isPairing = false
        resetPairingState()
        setLevel(.off)
        await bridge.disconnect()
    }

    /// Called by an explicit pairing start, never by settings construction or refresh.
    func suspendForPairing() -> UUID {
        let revision = UUID()
        accessRevision.withLock { $0 = revision }
        isPairing = true
        bridgeInstance?.retireForReplacement()
        bridgeInstance = nil
        laneTransport = nil
        return revision
    }

    func finishPairing(_ confirmed: CloudKitCompanionSecuritySession?, revision: UUID) throws {
        guard accessRevision.withLock({ $0 == revision }), isPairing else { throw CancellationError() }
        if let confirmed {
            security = confirmed
        }
        isPairing = false
        resetPairingState()
    }

    /// True once a confirmed pair is known. Without one, the keychain is read again only when the
    /// backoff allows; a failure other than a missing pair is retried on the next tick as before.
    func pairingAllowsSync(now: Date = Date()) async -> Bool {
        if pairingState == .active {
            return true
        }
        guard !isCheckingPairing, pairingRecheck.isDue(now) else { return false }
        isCheckingPairing = true
        defer { isCheckingPairing = false }
        let security = security
        let revision = accessRevision.withLock { $0 }
        let failure = await Task.detached { () -> (any Error)? in
            guard let security else { return CompanionPairingFailure.pairingRequired }
            do { try security.requireActiveChannel(); return nil } catch { return error }
        }.value
        guard accessRevision.withLock({ $0 == revision }), self.security === security else { return false }
        if failure == nil {
            pairingState = .active
            pairingRecheck = CompanionPairingRecheck()
        } else if CompanionPairingRecheck.meansNotPaired(failure) {
            pairingState = .required
            pairingRecheck.noteMissingPair(now)
        } else {
            pairingState = .unknown
        }
        return pairingState == .active
    }

    /// A failed mirror while paired may mean the pair was revoked elsewhere; the next tick checks.
    func notePairingMayHaveChanged() {
        guard pairingState == .active else { return }
        pairingState = .unknown
    }

    /// True once per switch to "pairing required", so the hint is shown once, not every tick.
    func takeMissingPairNotice() -> Bool {
        guard pairingState == .required, !announcedMissingPair else { return false }
        announcedMissingPair = true
        return true
    }

    private func resetPairingState() {
        pairingState = .unknown
        pairingRecheck = CompanionPairingRecheck()
        announcedMissingPair = false
    }

    func voiceSynchronization() async -> CloudKitVoiceConversationSync? {
        guard level != .off, !isPairing, let security else { return nil }
        guard await (try? Task.detached { try security.requireActiveChannel() }.value) != nil,
              level != .off, !isPairing else { return nil }
        return .init(protection: security.protection)
    }

    func askedAt(_ questionID: String, now: Date) -> Date {
        if let date = questionFirstSeen[questionID] {
            return date
        }
        questionFirstSeen[questionID] = now
        saveFirstSeen()
        return now
    }

    /// Read only: when the question was first seen, if it was.
    func firstSeen(_ questionID: String) -> Date? {
        questionFirstSeen[questionID]
    }

    /// Called with the open questions on every question-center pass, the companion on or off. A
    /// question missing only briefly (one snapshot, a restart) keeps its time; one gone for ten
    /// minutes is forgotten, so the same words asked later are a new instance.
    func noteQuestions(_ ids: Set<String>, now: Date = Date()) {
        var changed = false
        for id in ids where questionFirstSeen[id] == nil {
            questionFirstSeen[id] = now
            changed = true
        }
        questionGoneSince = questionGoneSince.filter { !ids.contains($0.key) }
        for id in questionFirstSeen.keys where !ids.contains(id) && questionGoneSince[id] == nil {
            questionGoneSince[id] = now
        }
        let gone = questionGoneSince.filter { now.timeIntervalSince($0.value) >= Self.forgetAfter }.keys
        for id in gone {
            questionFirstSeen[id] = nil
            questionGoneSince[id] = nil
            changed = true
        }
        if changed {
            saveFirstSeen()
        }
    }

    private func saveFirstSeen() {
        UserDefaults.cockpit.set(questionFirstSeen.mapValues(\.timeIntervalSince1970), forKey: Self.firstSeenKey)
    }
}

enum CompanionPairingState: Equatable {
    case unknown, required, active
}

/// When an unpaired Mac looks for a pair again: after 5 s, doubling up to 5 min, so the
/// question loop does not read the keychain every tick while nobody has paired.
struct CompanionPairingRecheck: Equatable {
    static let first: TimeInterval = 5
    static let longest: TimeInterval = 5 * 60

    private(set) var nextCheck = Date.distantPast
    private(set) var delay: TimeInterval = 0

    func isDue(_ now: Date) -> Bool {
        now >= nextCheck
    }

    mutating func noteMissingPair(_ now: Date) {
        delay = delay == 0 ? Self.first : min(delay * 2, Self.longest)
        nextCheck = now.addingTimeInterval(delay)
    }

    /// Only an absent, mismatched or revoked pair waits; other failures keep the old retry.
    static func meansNotPaired(_ error: (any Error)?) -> Bool {
        switch error {
        case let failure as CompanionPairingFailure:
            [.pairingRequired, .installationMismatch, .revoked].contains(failure)
        case let failure as CloudKitCompanionProtection.Failure:
            if case .pairingRequired = failure {
                true
            } else {
                false
            }
        default:
            false
        }
    }
}

public extension CockpitTerminationGate {
    /// What the mirror wrote since its last ledger save; a restart must not take older content for uploaded.
    static func flushCompanionMirror() {
        CockpitCompanion.shared.bridge.flushMirrorLedger()
    }
}
