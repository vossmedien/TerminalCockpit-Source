import CompanionAPI
import CompanionSecurity
import Foundation
import Observation

/// The iPhone side of TCPPAIR2 (ADR 0036) for one attempt: it finds the Mac's newest offer in the
/// CloudKit pairing zone, answers, checks the reveal and shows the code; the user only compares
/// and confirms. Foreign messages are dropped without ending the attempt; nothing is persisted.
@MainActor
@Observable
final class CompanionPairingPresentation {
    struct State: Sendable {
        var phase: CompanionPairingFlowV2.Phase = .idle
        var pending: CompanionPairingController.PendingConfirmation?
        var deadline: UInt64?
        var localConfirmed = false
        var peerConfirmed = false
        /// The message this step produced for the Mac: the join, or this iPhone's confirmation.
        var outgoing: CompanionPairingV2Message?

        init() {}
        init(_ snapshot: CompanionPairingFlowV2.Snapshot, outgoing: CompanionPairingV2Message? = nil) {
            phase = snapshot.phase
            pending = snapshot.pending
            deadline = snapshot.expiresAtMilliseconds
            localConfirmed = snapshot.localConfirmed
            peerConfirmed = snapshot.peerConfirmed
            self.outgoing = outgoing
        }
    }

    enum Action: Sendable {
        case offer(CompanionPairingV2Message), reveal(CompanionPairingV2Message)
        case confirm(CompanionPairingController.PendingConfirmation), peer(CompanionPairingV2Message), cancel
    }

    private(set) var state = State()
    private(set) var isBusy = false
    private(set) var isAdopted = false
    private(set) var error: String?
    private(set) var hasFailed = false
    /// The concrete failure for the sheet; the headline stays user-facing.
    private(set) var errorDetail: String?
    /// A pairing message that belonged to no attempt of this iPhone was dropped.
    private(set) var sawForeignMessage = false
    @ObservationIgnored private let perform: @Sendable (Action, UInt64) throws -> State
    @ObservationIgnored private let adopt: @MainActor (CompanionPairingController.PendingConfirmation) async throws
        -> Void
    @ObservationIgnored private let channel: (any CompanionPairingChannel)?
    @ObservationIgnored private let now: @Sendable () -> UInt64
    static let pollInterval: Duration = .milliseconds(1500)

    convenience init(
        flow: CompanionPairingFlowV2, channel: any CompanionPairingChannel,
        adopt: @escaping @MainActor (CompanionPairingController.PendingConfirmation) async throws -> Void,
    ) {
        self.init(perform: { action, now in
            var outgoing: CompanionPairingV2Message?
            switch action {
            case let .offer(offer): outgoing = try flow.acceptOffer(offer, nowMilliseconds: now)
            case let .reveal(reveal): try flow.acceptReveal(reveal, nowMilliseconds: now)
            case let .confirm(pending): outgoing = try flow.confirmLocally(displayed: pending, nowMilliseconds: now)
            case let .peer(confirmation): try flow.receivePeerConfirmation(confirmation, nowMilliseconds: now)
            case .cancel: try flow.cancel()
            }
            return try State(flow.snapshot(nowMilliseconds: now), outgoing: outgoing)
        }, adopt: adopt, channel: channel)
    }

    init(
        perform: @escaping @Sendable (Action, UInt64) throws -> State,
        adopt: @escaping @MainActor (CompanionPairingController.PendingConfirmation) async throws -> Void,
        channel: (any CompanionPairingChannel)? = nil,
        now: @escaping @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
        initialState: State = State(),
    ) {
        self.perform = perform
        self.adopt = adopt
        self.channel = channel
        self.now = now
        state = initialState
    }

    var canCloseWithoutCancel: Bool {
        state.phase == .paired || state.phase == .cancelled
    }

    /// Reads the pairing zone while the sheet is open, until the attempt ends.
    func poll() async {
        guard let channel else { return }
        while !Task.isCancelled, !hasFailed, !isAdopted, state.phase != .cancelled {
            if let posts = try? await channel.posts() {
                await handle(posts)
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    /// One poll step: answer the newest valid offer, take the matching reveal and Mac confirmation.
    func handle(_ posts: [CompanionPairingPost]) async {
        guard !hasFailed, !isAdopted, !isBusy else { return }
        switch state.phase {
        case .idle:
            await answerNewestOffer(posts)
        case .awaitingReveal:
            guard let pairID = state.outgoing?.pairID else { return }
            await applyFirst(posts, step: .reveal, pairID: pairID) { .reveal($0) }
        case .awaitingConfirmation where !state.peerConfirmed:
            guard let pairID = state.pending?.pairID else { return }
            await applyFirst(posts, step: .macConfirmation, pairID: pairID) { .peer($0) }
        default:
            return
        }
    }

    private func answerNewestOffer(_ posts: [CompanionPairingPost]) async {
        let time = now()
        for post in posts.reversed() where post.step == .offer {
            guard let offer = Self.decode(post), case let .offer(content) = offer,
                  time <= content.expiresAtMilliseconds, await run(.offer(offer))
            else { continue }
            await send(state.outgoing, step: .join)
            return
        }
    }

    /// Every candidate is tried, so a later forged post cannot hide the real one.
    private func applyFirst(
        _ posts: [CompanionPairingPost], step: CompanionPairingStep, pairID: UUID,
        action: (CompanionPairingV2Message) -> Action,
    ) async {
        for post in posts where post.step == step && post.pairID == pairID {
            if let message = Self.decode(post), await run(action(message)) {
                return
            }
        }
    }

    func confirmDisplayedCode() async {
        guard !hasFailed, !state.localConfirmed, let exact = state.pending else { return }
        if await run(.confirm(exact)) {
            await send(state.outgoing, step: .phoneConfirmation)
        }
    }

    /// A confirmed pair is not revoked by closing the successful sheet.
    func cancel() async -> Bool {
        guard !isBusy else { return false }
        if canCloseWithoutCancel {
            return true
        }
        _ = await run(.cancel)
        if let pairID = state.outgoing?.pairID ?? state.pending?.pairID {
            try? await channel?.clear(pairID: pairID)
        }
        return state.phase == .cancelled
    }

    func reportResetFailure(_ error: Error) {
        self.error = String(localized: "Lokales Zurücksetzen fehlgeschlagen. Bitte erneut versuchen.")
        errorDetail = String(reflecting: error)
    }

    func remainingSeconds(at date: Date) -> Int? {
        guard let deadline = state.deadline else { return nil }
        let milliseconds = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        guard milliseconds < deadline else { return 0 }
        return Int((deadline - milliseconds + 999) / 1000)
    }

    /// True when the step was applied; a foreign message is noted and leaves the attempt open.
    @discardableResult
    private func run(_ action: Action) async -> Bool {
        guard !isBusy, !isAdopted else { return false }
        isBusy = true
        error = nil
        errorDetail = nil
        defer { isBusy = false }
        do {
            let operation = perform
            let time = now()
            let previous = state.outgoing
            var next = try await Task.detached { try operation(action, time) }.value
            // A step that produces nothing keeps the last message this iPhone produced.
            if next.outgoing == nil {
                next.outgoing = previous
            }
            state = next
            try Task.checkCancellation()
            if state.phase == .paired {
                guard state.localConfirmed, state.peerConfirmed, let exact = state.pending else {
                    throw CompanionPairingFailure.confirmationMismatch
                }
                try await adopt(exact)
                isAdopted = true
            }
            return true
        } catch CompanionPairingV2Failure.foreignMessage {
            sawForeignMessage = true
            return false
        } catch {
            hasFailed = true
            self.error = Self.message(for: error, confirmed: state.phase == .paired)
            errorDetail = String(reflecting: error)
            return false
        }
    }

    private func send(_ message: CompanionPairingV2Message?, step: CompanionPairingStep) async {
        guard let message, let channel, let bytes = try? message.encoded() else { return }
        let post = CompanionPairingPost(pairID: message.pairID, step: step, bytes: bytes, postedAt: Date())
        try? await channel.post(post)
    }

    private static func decode(_ post: CompanionPairingPost) -> CompanionPairingV2Message? {
        try? CompanionPairingV2Message.decode(post.bytes)
    }

    private static func message(for error: Error, confirmed: Bool) -> String {
        if confirmed {
            return String(
                localized: """
                Beide Geräte haben bestätigt. Die Verbindung konnte nicht übernommen werden. \
                Keine automatische Wiederholung.
                """,
            )
        }
        if error as? CompanionSecurityFailure == .expired {
            return String(localized: "Zeit abgelaufen. Starte die Kopplung auf dem Mac neu.")
        }
        return String(
            localized: """
            Kopplung nicht bestätigt. Prüfe den Code auf beiden Geräten; \
            es wurde nichts automatisch erneut versucht.
            """,
        )
    }
}
