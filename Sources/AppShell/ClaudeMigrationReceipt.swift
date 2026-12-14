import CoreDomain
import Foundation
import SessionFeature

/// Durable source/target association. A failed launch reuses its prepared thread on retry.
/// A continuation remains pending until its exact native Codex user turn exists.
struct ClaudeMigrationReceipt: Codable, Equatable {
    let sourceThreadID: String
    let sourceAccountID: AccountID
    let targetAccountID: AccountID
    let targetThreadID: String
    let archivePath: String
    var continuation: String?
    var continuationSubmitted: Bool?
    var attached = false

    var isContinuationSubmitted: Bool {
        continuationSubmitted == true
    }
}

@MainActor
enum ClaudeMigrationReceipts {
    static let key = "cockpit.sessions.claude-migration-receipts"
    private static var recovering = Set<SessionID>()
    private static var cached: (data: Data?, values: [String: ClaudeMigrationReceipt])?

    static func load(_ id: SessionID, defaults: UserDefaults = .cockpit) -> ClaudeMigrationReceipt? {
        all(defaults: defaults)[id.rawValue.uuidString]
    }

    static func save(_ receipt: ClaudeMigrationReceipt, for id: SessionID, defaults: UserDefaults = .cockpit) {
        var values = all(defaults: defaults)
        guard values[id.rawValue.uuidString] != receipt else { return }
        values[id.rawValue.uuidString] = receipt
        if let data = try? JSONEncoder().encode(values) {
            defaults.set(data, forKey: key)
        }
    }

    static func remove(_ id: SessionID) {
        var values = all()
        values[id.rawValue.uuidString] = nil
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.cockpit.set(data, forKey: key)
        }
    }

    /// A submitted continuation is never read again (`receipt(for:)`, `beginRecovery` both require an
    /// open one), so it goes with its session. Pending receipts of live sessions stay.
    @discardableResult
    static func retain(sessions: Set<SessionID>, defaults: UserDefaults = .cockpit) -> Int {
        var values = all(defaults: defaults)
        let dropped = values.keys.filter { identifier in
            guard let uuid = UUID(uuidString: identifier) else { return true }
            guard sessions.contains(SessionID(rawValue: uuid)) else { return true }
            return values[identifier]?.isContinuationSubmitted == true
        }
        guard !dropped.isEmpty else { return 0 }
        for identifier in dropped {
            values[identifier] = nil
        }
        if let data = try? JSONEncoder().encode(values) {
            defaults.set(data, forKey: key)
        }
        return dropped.count
    }

    private static func all(defaults: UserDefaults = .cockpit) -> [String: ClaudeMigrationReceipt] {
        let data = defaults.data(forKey: key)
        if let cached, cached.data == data {
            return cached.values
        }
        let values = data.flatMap {
            try? JSONDecoder().decode([String: ClaudeMigrationReceipt].self, from: $0)
        } ?? [:]
        // Other processes may update defaults; byte equality keeps their changes observable.
        cached = (data, values)
        return values
    }

    static func receipt(for text: String, session: WorkspaceSession) -> ClaudeMigrationReceipt? {
        guard let receipt = load(session.id), !receipt.isContinuationSubmitted,
              receipt.targetAccountID == session.accountID, receipt.targetThreadID == session.threadID,
              receipt.continuation == text
        else { return nil }
        return receipt
    }

    static func acknowledgeContinuation(_ text: String, for session: WorkspaceSession) {
        guard var receipt = receipt(for: text, session: session)
        else { return }
        receipt.continuation = nil
        receipt.continuationSubmitted = true
        receipt.attached = true
        save(receipt, for: session.id)
    }

    static func beginRecovery(for session: WorkspaceSession) -> Bool {
        guard !recovering.contains(session.id), let receipt = load(session.id),
              !receipt.isContinuationSubmitted, receipt.targetAccountID == session.accountID,
              receipt.targetThreadID == session.threadID
        else { return false }
        recovering.insert(session.id)
        return true
    }

    static func finishRecovery(for id: SessionID) {
        recovering.remove(id)
    }
}

extension CockpitRootView {
    /// A crash after descriptor persistence is recoverable. Legacy receipts read only the target
    /// rollout; they never reconstruct an instruction from a local archive path.
    func recoverClaudeMigrationContinuations() {
        for session in workspaceSessions where !session.isClaudeSession {
            guard !CockpitClaudeMigration.inFlight.contains(session.id) else { continue }
            guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
                  runtime.threadID == session.threadID,
                  ClaudeMigrationReceipts.beginRecovery(for: session)
            else { continue }
            let commands = sessionCommands
            Task { @MainActor in
                defer { ClaudeMigrationReceipts.finishRecovery(for: session.id) }
                await recoverClaudeMigrationContinuation(for: session, commands: commands)
            }
        }
    }

    private func recoverClaudeMigrationContinuation(
        for session: WorkspaceSession,
        commands: SessionCommandCoordinator?,
    ) async {
        guard var receipt = ClaudeMigrationReceipts.load(session.id), !receipt.isContinuationSubmitted,
              receipt.targetAccountID == session.accountID, receipt.targetThreadID == session.threadID
        else { return }
        if receipt.continuation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            guard let commands,
                  let recovered = try? await commands.readInjectedHandoffText(
                      accountID: receipt.targetAccountID, threadID: receipt.targetThreadID,
                  ), !recovered.isEmpty
            else { return }
            guard let current = pendingMigrationReceipt(for: session) else { return }
            receipt = current
            receipt.continuation = receipt.continuation ?? recovered
            ClaudeMigrationReceipts.save(receipt, for: session.id)
        }
        guard let text = receipt.continuation else { return }
        let submitted = if let commands {
            await (try? commands.hasExactUserTurn(
                accountID: receipt.targetAccountID, threadID: receipt.targetThreadID, text: text,
            )) == true
        } else {
            false
        }
        guard let current = pendingMigrationReceipt(for: session), current.continuation == text else { return }
        receipt = current
        if submitted {
            ClaudeMigrationReceipts.acknowledgeContinuation(text, for: session)
            CockpitWorkerLinks.shared.acknowledgeInput(text, for: session.id)
            return
        }
        if CockpitWorkerLinks.shared.inputs[session.id]?.contains(text) != true {
            CockpitWorkerLinks.shared.queue(text, for: session.id)
        }
        receipt.attached = true
        ClaudeMigrationReceipts.save(receipt, for: session.id)
    }

    /// Recovery yields to native I/O; a concurrent acknowledgement or provider switch wins.
    private func pendingMigrationReceipt(for session: WorkspaceSession) -> ClaudeMigrationReceipt? {
        guard workspaceSessions.contains(where: {
            $0.id == session.id && $0.accountID == session.accountID && $0.threadID == session.threadID
        }), let receipt = ClaudeMigrationReceipts.load(session.id), !receipt.isContinuationSubmitted,
        receipt.targetAccountID == session.accountID, receipt.targetThreadID == session.threadID
        else { return nil }
        return receipt
    }
}
