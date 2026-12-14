import CoreDomain
import Foundation
import OrchestrationFeature

/// The OpenCode accounts a limit switch may target, with exactly the models their own catalog
/// offers. Only an OpenCode tile switches here, and only to its own provider: another provider never
/// takes its work silently (ADR 0057 point 8). The list is the one work-target rule's cache
/// (`OpenCodeWorkTargets.accountIDs`: listed, installed, signed in), never a second one. An account
/// another tile's service holds or a start reserves is no target (one service per account); the
/// switching session's own account stays one.
extension CockpitRootView {
    func openCodeSwitchCandidates(switching session: SessionID?) async -> [NewSessionTaskRequest.Candidate] {
        var candidates: [NewSessionTaskRequest.Candidate] = []
        for accountID in openCodeSwitchAccounts(switching: session) {
            guard targetAccountIsAvailable(accountID) else { continue }
            await modelCatalogController.load(accountID: accountID)
            let models = Self.candidateModels(modelCatalogController.state(for: accountID))
            guard !models.isEmpty else { continue }
            candidates.append(.init(
                provider: RuntimeProviderID.openCode.rawValue, accountID: accountID,
                alias: OpenCodeSessionSupport.alias(of: accountID), models: models,
                quota: OpenCodeFreeLimitState.isLimited(account: accountID)
                    ? "Limit bis zum Reset" : "Kontingent unbestätigt",
            ))
        }
        return candidates
    }

    /// The candidates a limited session is decided on: its own provider's, and for an OpenCode tile
    /// the OpenCode accounts. No other source gains an OpenCode target.
    func limitSwitchCandidates(for session: WorkspaceSession, base: [NewSessionTaskRequest.Candidate]) async
        -> [NewSessionTaskRequest.Candidate] {
        // An OpenCode source decides within OpenCode only (ADR 0057 point 8). The Codex/Claude
        // candidates would otherwise reach it through the coordinator fallback of the one rule.
        guard session.isOpenCodeSession else { return base }
        return await openCodeSwitchCandidates(switching: session.id)
    }

    /// The work targets a switch of `session` may land on: not occupied by another tile or start.
    func openCodeSwitchAccounts(switching session: SessionID?) -> [AccountID] {
        let busy = openCodeOccupiedAccounts(excluding: session)
        return (OpenCodeServicePerAccountSeam.targets ?? .shared).accountIDs.filter { !busy.contains($0) }
    }
}

extension CockpitRootView {
    /// A start's choice and its reservation in one main-actor step; the launch releases it on every exit.
    func reserveOpenCodeStartAccount(explicit: AccountID?, tile: SessionID) throws -> AccountID {
        let account = try openCodeWorkerAccount(explicit: explicit, excluding: tile)
        OpenCodeAccountReservations.reserve(account, tile: tile)
        return account
    }
}

/// OpenCode accounts whose start is under way: an account counts as occupied from its choice until the
/// tile is installed or the start fails. Two quick starts would otherwise both choose it (start race).
@MainActor
enum OpenCodeAccountReservations {
    private(set) static var reserved: [SessionID: AccountID] = [:]

    static func reserve(_ account: AccountID, tile: SessionID) {
        reserved[tile] = account
    }

    static func release(_ tile: SessionID) {
        reserved[tile] = nil
    }

    static func accounts(excluding tile: SessionID? = nil) -> Set<AccountID> {
        Set(reserved.filter { $0.key != tile }.values)
    }
}
