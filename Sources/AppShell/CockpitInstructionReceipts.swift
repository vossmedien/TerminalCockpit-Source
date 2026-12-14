import CoreDomain
import CryptoKit
import Foundation

/// Where an instruction the user's `instructAsUser` queued stands.
enum UserInstructionState: String, Codable, Equatable {
    /// Still in a session's input queue.
    case waiting
    /// Typed into the session as the user's words.
    case delivered
    /// Transport input completed; native acceptance is still unproven.
    case submitted
    /// The previous input may have happened; never replay it from this state.
    case unknown
    /// Gone from the queue without being typed: its session was closed or its tile removed.
    case dropped
    /// Waited past the defined expiry without its target starting; never sent.
    case expired
}

/// A receipt per queued instruction, so the iPhone's delivery line can tell "wartet" from
/// "zugestellt" and "verworfen": that the text left the queue said neither. Kept across restarts for
/// a day; only a digest of the text is kept, the text itself waits in the queue
/// (`CockpitWorkerLinks.inputs`).
@MainActor
enum CockpitInstructionReceipts {
    struct Receipt: Codable, Equatable {
        /// The session whose queue holds the text; a relaunched worker's receipts follow it (`move`).
        var session: UUID
        let digest: String
        var state: UserInstructionState
        let queuedAt: Date
    }

    static let key = "cockpit.user-instructions.receipts"
    static let lifetime: TimeInterval = 24 * 60 * 60

    static func add(
        _ text: String, for session: SessionID, defaults: UserDefaults = .cockpit, now: Date = Date(),
    ) -> UUID {
        let id = UUID()
        var receipts = load(defaults).filter { now.timeIntervalSince($0.value.queuedAt) < lifetime }
        receipts[id] = Receipt(session: session.rawValue, digest: digest(text), state: .waiting, queuedAt: now)
        save(receipts, defaults)
        return id
    }

    /// An instruction the user queued for `session` waits for this text; the queue keeps it when a
    /// worker reports.
    static func isWaiting(_ text: String, in session: SessionID, defaults: UserDefaults = .cockpit) -> Bool {
        let digest = digest(text)
        return load(defaults).values.contains {
            $0.digest == digest && $0.state == .waiting && $0.session == session.rawValue
        }
    }

    /// `session` typed `text`: its receipts waiting for it are done. Another session's receipt for the
    /// same words still waits in that session's queue ("weiter" to two working sessions).
    static func noteTyped(_ text: String, in session: SessionID, defaults: UserDefaults = .cockpit) {
        let digest = digest(text)
        update(defaults) { receipt in
            guard receipt.digest == digest, receipt.state == .waiting, receipt.session == session.rawValue
            else { return }
            receipt.state = .delivered
        }
    }

    /// A lost worker started again in a new tile takes its waiting inputs along
    /// (`CockpitWorkerLinks.move`), and with them their receipts.
    static func move(_ worker: SessionID, to tile: SessionID, defaults: UserDefaults = .cockpit) {
        update(defaults) { receipt in
            guard receipt.session == worker.rawValue else { return }
            receipt.session = tile.rawValue
        }
    }

    private static func update(_ defaults: UserDefaults, _ change: (inout Receipt) -> Void) {
        let receipts = load(defaults)
        let changed = receipts.mapValues { receipt in
            var receipt = receipt
            change(&receipt)
            return receipt
        }
        if changed != receipts {
            save(changed, defaults)
        }
    }

    /// Nil for an unknown or expired receipt. A waiting one whose text its session's queue no longer
    /// holds was dropped; `queued` are the texts each session's queue holds now.
    static func state(
        of id: UUID, queued: [SessionID: [String]], defaults: UserDefaults = .cockpit,
    ) -> (state: UserInstructionState, session: SessionID)? {
        var receipts = load(defaults)
        guard let receipt = receipts[id] else { return nil }
        let session = SessionID(rawValue: receipt.session)
        guard receipt.state == .waiting, !(queued[session] ?? []).contains(where: { digest($0) == receipt.digest })
        else {
            return (receipt.state, session)
        }
        receipts[id]?.state = .dropped
        save(receipts, defaults)
        return (.dropped, session)
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func waitingReceiptIDs(
        for text: String, in session: SessionID, defaults: UserDefaults = .cockpit,
    ) -> [UUID] {
        let identity = digest(text)
        return load(defaults).filter {
            $0.value.session == session.rawValue && $0.value.digest == identity
                && [.waiting, .unknown].contains($0.value.state)
        }.keys.sorted { $0.uuidString < $1.uuidString }
    }

    static func noteUnknown(_ text: String, in session: SessionID, defaults: UserDefaults = .cockpit) {
        let identity = digest(text)
        update(defaults) {
            guard $0.session == session.rawValue, $0.digest == identity, $0.state == .waiting else { return }
            $0.state = .unknown
        }
    }

    /// The input expired from the queue; the sender's receipt says so instead of silently vanishing.
    static func noteExpired(_ text: String, in session: SessionID, defaults: UserDefaults = .cockpit) {
        let identity = digest(text)
        update(defaults) {
            guard $0.session == session.rawValue, $0.digest == identity, $0.state == .waiting else { return }
            $0.state = .expired
        }
    }

    /// Receipts past their lifetime and of sessions that left the workspace. A live session's
    /// receipt stays, so the iPhone's delivery line keeps saying what happened.
    @discardableResult
    static func retain(
        sessions: Set<SessionID>, defaults: UserDefaults = .cockpit, now: Date = Date(),
    ) -> Int {
        let receipts = load(defaults)
        let kept = receipts.filter { _, receipt in
            now.timeIntervalSince(receipt.queuedAt) < lifetime
                && sessions.contains(SessionID(rawValue: receipt.session))
        }
        guard kept.count != receipts.count else { return 0 }
        save(kept, defaults)
        return receipts.count - kept.count
    }

    private static func load(_ defaults: UserDefaults) -> [UUID: Receipt] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([UUID: Receipt].self, from: data)) ?? [:]
    }

    static func queuedAt(of id: UUID, defaults: UserDefaults = .cockpit) -> Date? {
        load(defaults)[id]?.queuedAt
    }

    private static func save(_ receipts: [UUID: Receipt], _ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(receipts) {
            defaults.set(data, forKey: key)
        }
    }
}
