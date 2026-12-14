import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// AC-O2 in the app: a failed local check or a reviewer's "nicht bestanden" goes back to the bound
/// worker with its proof, or escalates after two rounds. The rule lives in `BoardFailureReturn`; the
/// round is the delegation's acceptance budget (`correctionRounds` on its session receipt), the same
/// count the lead's `changesRequested` uses. This type only stores which proof was handled and delivers.
actor CockpitBoardFailureHandler: BoardFailureHandling {
    private struct Entry: Codable {
        var round: Int?
        var complete: Bool
    }

    private let file: URL
    private let inbox: DelegationInbox
    private let send: @MainActor @Sendable (BoardWorkBinding, String, String) async -> Bool
    /// Loaded on first use inside the actor, so a report never reads the file on the main thread.
    private var loaded: [String: Entry]?

    init(
        file: URL = OpenCodeSessionSupport.applicationSupport.appending(path: "board-failures.json"),
        inbox: DelegationInbox = .standard,
        send: @escaping @MainActor @Sendable (BoardWorkBinding, String, String) async -> Bool,
    ) {
        self.file = file
        self.inbox = inbox
        self.send = send
    }

    private var entries: [String: Entry] {
        get {
            if let loaded {
                return loaded
            }
            let read = (try? Data(contentsOf: file))
                .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
            loaded = read ?? [:]
            return loaded ?? [:]
        }
        set { loaded = newValue }
    }

    func correctionRounds(delegationID: String) -> Int {
        inbox.sessionReceipt(id: delegationID)?.cost?.correctionRounds ?? 0
    }

    func recordRound(delegationID: String, round: Int) {
        _ = inbox.updateSessionCost(id: delegationID, now: Date()) {
            $0.correctionRounds = max($0.correctionRounds ?? 0, round)
        }
    }

    func claimedRound(eventID: String) -> Int? {
        entries[eventID]?.round
    }

    func claim(eventID: String, round: Int) {
        entries[eventID] = Entry(round: round, complete: false)
        persist()
    }

    func isComplete(eventID: String) -> Bool {
        entries[eventID]?.complete == true
    }

    func complete(eventID: String) {
        entries[eventID] = Entry(round: entries[eventID]?.round, complete: true)
        persist()
    }

    func deliver(to binding: BoardWorkBinding, eventID: String, text: String) async -> Bool {
        await send(binding, eventID, text)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

extension CockpitRootView {
    /// Entry for every source of a failure proof. Idempotent per `event.eventID`.
    @discardableResult
    func reportBoardFailure(_ event: BoardFailureEvent) async -> BoardFailureOutcome? {
        guard let board = CockpitBoardComposition.shared.connectedAdapter else { return nil }
        let handler = CockpitBoardFailureHandler { [self] binding, eventID, text in
            await returnBoardFailureToWorker(binding, eventID: eventID, text: text)
        }
        return try? await BoardFailureService(board: board, handling: handler).report(event)
    }

    /// Cockpit-sent text through the durable instruction queue under an intent derived from the proof, so a
    /// repeat never types twice. True once it is queued or sent; false when the worker is gone.
    private func returnBoardFailureToWorker(_ binding: BoardWorkBinding, eventID: String, text: String) async -> Bool {
        guard let session = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString.caseInsensitiveCompare(binding.sessionID) == .orderedSame
        }), runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { return false }
        let intent = CockpitBoardWaitingQuestions.stableUUID("board-failure/v1|" + eventID).uuidString
        let receipt = await enqueueNativeInstruction(
            intentID: intent, payloadIdentity: "board-failure", text: text, into: session, sender: .cockpit,
        )
        if receipt.phase == .waiting {
            deliverQueuedInputs(explicitTarget: session.id)
        }
        return ![.failed, .rejected, .unknown].contains(receipt.phase)
    }
}
