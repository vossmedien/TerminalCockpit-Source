import ClaudeCLIAdapter
import CoreDomain
import Foundation
import MacIntegration

/// What a user's text to a Claude tile's socket came to, for a path without a journal record.
enum UserChannelOutcome: Equatable {
    /// Taken, held in the tile, or sent without proof; it is never typed as well.
    case sent(SessionRelayOutcome)
    /// Nothing went out: no channel for this text or tile; the typed path takes it.
    case typed
    /// It may have gone out and nothing shows it arrived: no second try, the user's words come back.
    case undelivered
}

/// The one per-install secret behind a tile's user channel name (ADR 0027), and which running
/// processes were started for it. The Cockpit is the only holder of the secret, and the name it derives
/// reaches nothing but the tile's own launch prompt.
@MainActor
enum CockpitUserChannel {
    /// The secret this run names tiles with, fixed at its first use: a tile's name must not change
    /// while its process runs. It lives in the keychain (`CockpitSecretStore.Item.userChannelSecret`).
    private static var chosenSecret: String?
    /// A process's command line never changes, and a queue pass asks for every tile.
    private static var launched = [String: Bool]()
    /// Processes found in auto mode (`ClaudeUserChannel.speaksForUser`): their user texts stay typed
    /// until the next start, while peers' messages keep the socket.
    static var typedProcesses = Set<String>()

    /// The name a tile is launched with; waits for the keychain at most its deadline.
    static func name(for tile: SessionID, secrets: CockpitSecretStore = .cockpit) async -> String {
        await ClaudeUserChannel.name(secret: secret(secrets), tile: tile.rawValue)
    }

    /// The name of a running tile, without waiting: nil until the secret is loaded, and the text
    /// then takes the typed path.
    static func knownName(for tile: SessionID, secrets: CockpitSecretStore = .cockpit) -> String? {
        if chosenSecret == nil, let stored = secrets.string(.userChannelSecret), !stored.isEmpty {
            chosenSecret = stored
        }
        return chosenSecret.map { ClaudeUserChannel.name(secret: $0, tile: tile.rawValue) }
    }

    /// A new secret only when the keychain answered that none exists. When it cannot answer, this
    /// run takes a secret of its own and stores nothing: tiles of the earlier run then stay typed,
    /// and the stored secret is never replaced.
    private static func secret(_ secrets: CockpitSecretStore) async -> String {
        if let chosenSecret {
            return chosenSecret
        }
        let lookup = await secrets.value(.userChannelSecret)
        if let chosenSecret {
            return chosenSecret
        }
        let secret: String
        switch lookup {
        case let .value(data) where String(bytes: data, encoding: .utf8)?.isEmpty == false:
            secret = String(bytes: data, encoding: .utf8) ?? fresh()
        case .absent, .value:
            secret = fresh()
            secrets.set(.userChannelSecret, Data(secret.utf8))
        case .unavailable:
            secret = fresh()
        }
        chosenSecret = secret
        return secret
    }

    private static func fresh() -> String {
        UUID().uuidString + UUID().uuidString
    }

    /// Tiles whose question an agent is answering (`cockpit_inbox_action`, `cockpit_session_answer`): its
    /// words take a question's reply route, but never the user's name.
    private static var agentAnswers = [SessionID: Int]()

    static func answeringAsAgent<T: Sendable>(_ tile: SessionID, _ work: @MainActor () async -> T) async -> T {
        agentAnswers[tile, default: 0] += 1
        defer { agentAnswers[tile] = (agentAnswers[tile] ?? 0) > 1 ? (agentAnswers[tile] ?? 0) - 1 : nil }
        return await work()
    }

    static func agentAnswers(_ tile: SessionID) -> Bool {
        agentAnswers[tile] != nil
    }

    static func wasLaunched(pid: Int32, for name: String) -> Bool {
        let key = CockpitRefusingInboxes.key(pid) + "|" + name
        if let known = launched[key] {
            return known
        }
        let found = ClaudeUserChannel.arguments(of: pid).map { ClaudeUserChannel.isLaunched(for: name, arguments: $0) }
        if let found {
            launched[key] = found
        }
        return found ?? false
    }
}

extension CockpitRootView {
    /// What the user wrote just now: the Mac's input, the iPhone, the lead chat and a review comment. A
    /// schedule, a work package or a capacity command runs under the user's sender in the journal, but
    /// nobody wrote it for this moment, and another session can create it, so it never gets the user's name.
    private static let userWordScopes: Set<String?> = [
        nil, ProjectLeadBinding.userInstructionScope, CockpitCompanionQueuedInstructions.directScope,
        CockpitCompanionQueuedInstructions.authorizationScope, CockpitGitReviewComment.scope,
    ]

    static func isUserWords(_ record: NativeInstructionRecord) -> Bool {
        record.receipt.phase == .waiting && record.senderIdentifier == SessionInputSender.user.rawValue
            && userWordScopes.contains(record.receipt.authorizationScope) && record.workDraft == nil
    }

    /// The user's text may go over a Claude tile's socket: their own plain message, no plan start or
    /// goal request. Worker briefs and `/goal` stay typed.
    static func takesUserChannel(_ record: NativeInstructionRecord) -> Bool {
        record.receipt.target.engineIdentifier == "claude" && isUserWords(record)
            && record.receipt.launchPlan == nil && record.receipt.goalRequest == nil
            && takesUserText(record.text)
    }

    /// `ClaudeUserChannel.takes` at any size: a longer text goes as a file (`ClaudePeerEnvelope.oversized`).
    static func takesUserText(_ text: String) -> Bool {
        let start = text.trimmingCharacters(in: .whitespacesAndNewlines).first
        return start != nil && start != "/" && start != "!"
    }

    /// Why a running Claude tile takes no user text over its channel (`userChannelName` nil).
    func userChannelFallbackReason(_ session: WorkspaceSession, pid: Int32) -> ClaudeTypedFallback.Reason {
        let key = CockpitRefusingInboxes.key(pid)
        if CockpitRefusingInboxes.processes.contains(key) {
            return .refusingInbox
        }
        if CockpitUserChannel.typedProcesses.contains(key) {
            return .autoMode
        }
        if ClaudeAccountsController.shared.isAPI(session.accountID) {
            return .noUserChannel
        }
        guard let name = CockpitUserChannel.knownName(for: session.id),
              CockpitUserChannel.wasLaunched(pid: pid, for: name) else { return .noUserChannel }
        return .noSocket
    }

    /// The name this running tile takes the user's texts under; nil for a tile started before the
    /// channel existed, an API tile, or one whose inbox refused. Those stay typed.
    func userChannelName(_ session: WorkspaceSession, pid: Int32) -> String? {
        guard session.isClaudeSession, !ClaudeAccountsController.shared.isAPI(session.accountID),
              !CockpitRefusingInboxes.processes.contains(CockpitRefusingInboxes.key(pid)),
              !CockpitUserChannel.typedProcesses.contains(CockpitRefusingInboxes.key(pid)) else { return nil }
        guard let name = CockpitUserChannel.knownName(for: session.id),
              CockpitUserChannel.wasLaunched(pid: pid, for: name) else { return nil }
        let directory = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        return (try? ClaudePeerMessenger.socket(pid: pid, configurationDirectory: directory)) == nil ? nil : name
    }

    func userChannelOpen(_ session: WorkspaceSession) -> Bool {
        guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
              let pid = lifecycle.processIdentifier else { return false }
        return userChannelName(session, pid: pid) != nil
    }

    /// The user's answer to a question in the tile's conversation, without a journal record of its own.
    /// A dialog on screen takes its choice in the terminal, and an automatic answer is not the user's.
    /// The user's typed answer is a marked fallback: the chat says once why (TC#268 P5).
    func relayUserAnswer(
        _ text: String, to sessionID: SessionID, stillWanted: (() -> Bool)?,
    ) async -> UserChannelOutcome {
        guard Self.takesUserText(text), !CockpitUserChannel.agentAnswers(sessionID),
              let session = workspaceSessions.first(where: { $0.id == sessionID }),
              let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle, lifecycle.isRunning,
              let pid = lifecycle.processIdentifier,
              let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return .typed }
        let name = userChannelName(session, pid: pid)
        if let reason = Self.typedAnswerReason(
            dialogOpen: ClaudeDialogGuard.isOpen(sessionID, screen: lifecycle.liveScreenText), channel: name != nil,
            otherwise: { userChannelFallbackReason(session, pid: pid) },
        ) {
            await noteTypedAnswer(text, reason: reason, session: session)
            return .typed
        }
        guard let name else { return .typed }
        let tile = claudePeerTile(session, pid: pid)
        var began = false
        let sent: ClaudeCockpitRelay.Sent
        do {
            sent = try await CockpitTypingLock.run(sessionID, until: Date().addingTimeInterval(30)) {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                guard stillWanted?() ?? true else { throw SessionInputNotWanted() }
                began = true
                return try await Task.detached(priority: .userInitiated) {
                    try ClaudeCockpitRelay.send(text, as: name, to: tile)
                }.value
            }
        } catch {
            let outcome = unsentUserAnswer(error, began: began, pid: pid)
            if began, outcome == .typed, error is ClaudePeerUnavailable {
                await noteTypedAnswer(text, reason: ClaudeTypedFallback.Reason(error), session: session)
            }
            return outcome
        }
        let delivery = await Task.detached(priority: .utility) {
            await ClaudeCockpitRelay.awaitDelivery(sent, to: tile)
        }.value
        return await settledUserAnswer(delivery, session: session, pid: pid)
    }

    private func noteTypedAnswer(_ text: String, reason: ClaudeTypedFallback.Reason, session: WorkspaceSession) async {
        let key = "answer:\(session.id.rawValue):\(text.hashValue)"
        await noteTypedFallback(key: key, reason: reason, sender: .user, session: session)
    }

    /// The user's reply over the channel: true when it went out, thrown when it may have and is unproven.
    func relayedUserReply(_ text: String, to sessionID: SessionID) async throws -> Bool {
        switch await relayUserAnswer(text, to: sessionID, stillWanted: nil) {
        case .sent: true
        case .undelivered: throw SessionInputUndelivered()
        case .typed: false
        }
    }

    /// An open dialog takes the answer in the terminal first; without the channel, why it is missing.
    static func typedAnswerReason(
        dialogOpen: Bool, channel: Bool, otherwise: () -> ClaudeTypedFallback.Reason,
    ) -> ClaudeTypedFallback.Reason? {
        dialogOpen ? .openDialog : channel ? nil : otherwise()
    }

    func unsentUserAnswer(_ error: Error, began: Bool, pid: Int32) -> UserChannelOutcome {
        guard began else { return .typed }
        if error as? ClaudePeerUnavailable == .writeFailed {
            CockpitUserChannel.typedProcesses.insert(CockpitRefusingInboxes.key(pid))
            return .undelivered
        }
        // Nothing connected, so nothing left: this process takes its texts typed from now on.
        noteClosedChannel(error, pid: pid)
        return .typed
    }

    /// Auto mode closes the channel for the user's texts only, anything else for all. That includes a text
    /// whose file could not be written: with the channel open, the queue would offer it again for good.
    func noteClosedChannel(_ error: Error, pid: Int32) {
        if error as? ClaudePeerUnavailable == .autoMode {
            CockpitUserChannel.typedProcesses.insert(CockpitRefusingInboxes.key(pid))
        } else {
            CockpitRefusingInboxes.processes.insert(CockpitRefusingInboxes.key(pid))
        }
    }

    func settledUserAnswer(
        _ delivery: ClaudePeerDelivery, session: WorkspaceSession, pid: Int32,
    ) async -> UserChannelOutcome {
        let outcome: SessionRelayOutcome
        switch delivery {
        case .delivered: outcome = .delivered
        case .held: outcome = .held
        case .pending:
            CockpitUserChannel.typedProcesses.insert(CockpitRefusingInboxes.key(pid))
            return .undelivered
        case .notDelivered:
            CockpitRefusingInboxes.processes.insert(CockpitRefusingInboxes.key(pid))
            return .undelivered
        }
        await noteRelay(outcome, sender: .user, session: session)
        return .sent(outcome)
    }
}
