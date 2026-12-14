import CloudKitCompanionAdapter
import CockpitInboxFeature
import CompanionAPI
import CompanionSecurity
import Foundation
import Observation

/// The Mac side of TCPPAIR2 (ADR 0036): pairing messages travel through the CloudKit pairing zone
/// while the sheet is open; the user only compares the code and confirms. Nothing secret is posted.
/// Only the user's explicit "codes do not match" counts as a failed attempt (ADR 0036).
@MainActor
@Observable
final class CompanionMacPairingController {
    enum Stage: Equatable {
        case idle, waitingForPhone, comparing, paired, expired, rejected, paused(until: Date), failed
    }

    private(set) var stage = Stage.idle
    private(set) var snapshot: CompanionPairingFlowV2.Snapshot?
    private(set) var isBusy = false
    /// A message that belonged to no attempt of this Mac was dropped; the attempt continues.
    private(set) var sawForeignMessage = false
    /// The concrete cause when the sheet cannot start; the UI keeps the generic contract text.
    private(set) var failureDetail: String?
    /// Seconds left in this attempt, updated on each poll tick; no separate UI timer (UI thread gate).
    private(set) var remainingSeconds: Int?
    @ObservationIgnored private let companion: CockpitCompanion
    @ObservationIgnored private let channel: any CompanionPairingChannel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var flow: CompanionPairingFlowV2?
    @ObservationIgnored private var session: CloudKitCompanionSecuritySession?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var pairID: UUID?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var attempt = UUID()
    static let attemptsKey = "cockpit.companion.pairing-attempts"
    static let pollInterval: Duration = .milliseconds(1500)

    init(
        companion: CockpitCompanion, channel: any CompanionPairingChannel = CloudKitCompanionPairingChannel(),
        defaults: UserDefaults = .cockpit,
    ) {
        self.companion = companion
        self.channel = channel
        self.defaults = defaults
    }

    var code: String? {
        snapshot?.pending?.verificationCode
    }

    var expiresAt: Date? {
        snapshot?.expiresAtMilliseconds.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    var canConfirm: Bool {
        !isBusy && stage == .comparing && snapshot?.localConfirmed == false
    }

    var isWaitingForPhoneConfirmation: Bool {
        stage == .comparing && snapshot?.localConfirmed == true && snapshot?.peerConfirmed == false
    }

    /// Starts when the sheet opens: clears old pairing posts, posts the offer and waits for the iPhone.
    func begin() async {
        guard !isBusy, flow == nil, let session = companion.security else { return }
        isBusy = true
        failureDetail = nil
        defer { isBusy = false }
        var flow = CompanionPairingFlowV2(session.makePairingFlow())
        let attempts = attempts
        do {
            let started = try await start(flow, attempts: attempts, session: session)
            let offer = started.offer
            flow = started.flow
            revision = companion.suspendForPairing()
            self.session = session
            self.flow = flow
            pairID = offer.pairID
            try await channel.clearAll()
            try await channel.post(Self.post(offer, step: .offer))
            snapshot = try flow.snapshot(nowMilliseconds: Self.now())
            stage = .waitingForPhone
            updateRemainingSeconds()
            startPolling()
        } catch let CompanionPairingV2Failure.paused(until) {
            stage = .paused(until: until)
        } catch {
            stage = .failed
            failureDetail = String(reflecting: error)
        }
    }

    /// A marker/registry without its Keychain identity cannot be repaired by reading it. Only an
    /// explicit pairing start and only while no active pair exists may clear those private slots and
    /// retry once; a valid pair is never deleted here.
    nonisolated static func mayResetSecrets(after error: Error, hasActiveChannel: Bool) -> Bool {
        (error as? CompanionPairingFailure) == .installationMismatch && !hasActiveChannel
    }

    private func start(
        _ flow: CompanionPairingFlowV2, attempts: CompanionPairingAttempts,
        session: CloudKitCompanionSecuritySession,
    ) async throws -> (offer: CompanionPairingV2Message, flow: CompanionPairingFlowV2) {
        do {
            let offer = try await Task.detached {
                try flow.beginMac(nowMilliseconds: Self.now(), attempts: attempts)
            }.value
            return (offer, flow)
        } catch {
            guard Self.mayResetSecrets(
                after: error, hasActiveChannel: (try? session.requireActiveChannel()) != nil,
            ) else { throw error }
            try CompanionDeviceKeychain().removeAll()
            let fresh = CompanionPairingFlowV2(session.makePairingFlow())
            let offer = try await Task.detached {
                try fresh.beginMac(nowMilliseconds: Self.now(), attempts: attempts)
            }.value
            return (offer, fresh)
        }
    }

    /// Only after the user compared the code shown here with the iPhone's.
    func confirmCode() async {
        guard canConfirm, let flow, let pending = snapshot?.pending else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let message = try await Task.detached {
                try flow.confirmLocally(displayed: pending, nowMilliseconds: Self.now())
            }.value
            try await channel.post(Self.post(message, step: .macConfirmation))
            try await refresh()
        } catch {
            await end(.failed, countsAsFailure: false)
        }
    }

    /// "Codes stimmen nicht": the only outcome that counts toward the attempt pause.
    func rejectCode() async {
        guard stage == .comparing else { return }
        await end(.rejected, countsAsFailure: true)
    }

    /// Dismissal cancels only pending authority; a completed pair must survive closing its sheet.
    func close() async {
        if stage == .waitingForPhone || stage == .comparing {
            await end(.idle, countsAsFailure: false)
        }
        flow = nil
    }

    private func end(_ stage: Stage, countsAsFailure: Bool) async {
        polling?.cancel()
        polling = nil
        attempt = UUID()
        if let flow {
            try? await Task.detached {
                if (try? flow.snapshot(nowMilliseconds: Self.now()).phase) != .paired {
                    try flow.cancel()
                }
            }.value
        }
        if let revision {
            try? companion.finishPairing(nil, revision: revision)
            self.revision = nil
        }
        if let pairID {
            try? await channel.clear(pairID: pairID)
        }
        if countsAsFailure {
            var attempts = attempts
            attempts.noteFailure(Date())
            save(attempts)
        }
        self.stage = stage
    }

    private func startPolling() {
        polling?.cancel()
        let current = attempt
        polling = Task { [weak self] in
            // Abfrageschleife: 1,5 s nur während der Kopplung (CloudKit ohne Push); endet mit Abschluss, Abbruch oder Ablauf (expiresAt).
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, current == attempt, stage == .waitingForPhone || stage == .comparing else { return }
                updateRemainingSeconds()
                if let expiresAt, Date() > expiresAt {
                    await end(.expired, countsAsFailure: false)
                    return
                }
                do {
                    try await step()
                } catch let error as CompanionSecurityFailure where error == .expired {
                    await end(.expired, countsAsFailure: false)
                    return
                } catch {
                    // A transient CloudKit error is retried on the next poll until the attempt expires.
                }
            }
        }
    }
}

/// Channel polling and attempt bookkeeping, kept apart from the sheet-facing actions above.
private extension CompanionMacPairingController {
    /// One poll: answer the first join to this offer with the reveal, take the iPhone's confirmation.
    func step() async throws {
        guard let flow, let pairID else { return }
        let posts = try await channel.posts().filter { $0.pairID == pairID }
        if stage == .waitingForPhone {
            for join in posts where join.step == .join {
                guard let message = try? CompanionPairingV2Message.decode(join.bytes) else {
                    sawForeignMessage = true
                    continue
                }
                do {
                    let reveal = try await Task.detached {
                        try flow.acceptJoin(message, nowMilliseconds: Self.now())
                    }.value
                    try await channel.post(Self.post(reveal, step: .reveal))
                    stage = .comparing
                    break
                } catch CompanionPairingV2Failure.foreignMessage {
                    sawForeignMessage = true
                }
            }
        }
        if stage == .comparing, snapshot?.peerConfirmed == false {
            // Every candidate is tried, so a later forged post cannot hide the iPhone's confirmation.
            for confirmation in posts where confirmation.step == .phoneConfirmation {
                do {
                    let message = try CompanionPairingV2Message.decode(confirmation.bytes)
                    try await Task.detached {
                        try flow.receivePeerConfirmation(message, nowMilliseconds: Self.now())
                    }.value
                    break
                } catch let error as CompanionSecurityFailure where error == .expired {
                    throw error
                } catch {
                    sawForeignMessage = true
                }
            }
        }
        try await refresh()
    }

    func refresh() async throws {
        guard let flow, let session else { return }
        let result = try await Task.detached {
            let snapshot = try flow.snapshot(nowMilliseconds: Self.now())
            let confirmed = try snapshot.phase == .paired
                ? snapshot.pending.map { try session.confirmedPair($0) } : nil
            return (snapshot, confirmed)
        }.value
        snapshot = result.0
        if let confirmed = result.1, let revision {
            try companion.finishPairing(confirmed, revision: revision)
            self.revision = nil
            stage = .paired
            polling?.cancel()
            var attempts = attempts
            attempts.noteSuccess()
            save(attempts)
            if let pairID {
                try? await channel.clear(pairID: pairID)
            }
        }
    }

    var attempts: CompanionPairingAttempts {
        defaults.data(forKey: Self.attemptsKey)
            .flatMap { try? JSONDecoder().decode(CompanionPairingAttempts.self, from: $0) } ?? .init()
    }

    func save(_ attempts: CompanionPairingAttempts) {
        defaults.set(try? JSONEncoder().encode(attempts), forKey: Self.attemptsKey)
    }

    nonisolated static func post(
        _ message: CompanionPairingV2Message, step: CompanionPairingStep,
    ) throws -> CompanionPairingPost {
        try CompanionPairingPost(pairID: message.pairID, step: step, bytes: message.encoded(), postedAt: Date())
    }

    private nonisolated static func now() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }

    func updateRemainingSeconds() {
        remainingSeconds = expiresAt.map { max(0, Int($0.timeIntervalSinceNow.rounded(.up))) }
    }
}
