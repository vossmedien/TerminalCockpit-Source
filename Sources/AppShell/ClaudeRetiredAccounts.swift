import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// A Claude subscription account the user removed from the list. Removing drops the list entry only;
/// its isolated folder (`Accounts/<ID>/ClaudeConfig`) stays with the conversations of the tiles bound
/// to it. Such a tile is still a Claude tile: before 16.11.2026 it read as Codex once its account left
/// the list, so every switch away looked for a Codex commander of the removed account and failed with
/// "Das zugehörige Accountprofil ist nicht verfügbar" (TC#102, VSMCrawler lead 9A500B29).
@MainActor
enum ClaudeRetiredAccounts {
    /// Every account with an isolated Claude folder, read once off the main thread; listed accounts
    /// are filtered at the question. Until the first read ends nothing counts as retired.
    private static var folders: Set<AccountID> = []
    private nonisolated static let snapshotLock = NSLock()
    private nonisolated(unsafe) static var snapshotFolders: Set<AccountID> = []
    private static var loading: Task<Void, Never>?
    private static var generation = 0

    nonisolated static func containsSnapshot(_ id: AccountID) -> Bool {
        snapshotLock.withLock { snapshotFolders.contains(id) }
    }

    /// A Claude identity that is no longer in the list: its folder exists, no listed account owns it.
    static func contains(_ id: AccountID, accounts: ClaudeAccountsController = .shared) -> Bool {
        if loading == nil {
            loading = Task { await read() }
        }
        guard id != ClaudeSessionSupport.accountID, accounts.account(id) == nil, !accounts.isAPI(id) else {
            return false
        }
        return folders.contains(id)
    }

    /// The reason a tile at a removed account failed, and the existing ways out: the tile's own
    /// account switch, or a new lead. Before TC#68 such a lead read only "Fehler".
    nonisolated static let removedReason = "Konto entfernt"
    nonisolated static let removedNextStep = """
    Nächster Schritt: über „Modell/Anbieter wechseln …“ (cockpit_runtime_switch) an ein verfügbares Konto \
    neu binden oder den Lead neu anlegen.
    """

    /// The status reason `cockpit_sessions` shows for a failed tile whose Claude account was removed:
    /// the start failed on `ClaudeSessionError.accountRemoved`, so "failed" gets its reason and way out.
    static func failureReason(
        accountID: AccountID, failed: Bool, accounts: ClaudeAccountsController = .shared,
    ) -> String? {
        guard failed, contains(accountID, accounts: accounts) else { return nil }
        return "\(removedReason). \(removedNextStep)"
    }

    /// Waits for the first folder read; the inventory awaits it before it counts orphaned sessions.
    static func load() async {
        let task = loading ?? Task { await read() }
        loading = task
        await task.value
    }

    /// An account removed in this run whose folder the startup read did not see yet.
    static func noteRemoved(_ id: AccountID) {
        folders.insert(id)
        snapshotLock.withLock { _ = snapshotFolders.insert(id) }
    }

    private static func read() async {
        let started = generation
        let found = await Task.detached(priority: .utility) { ClaudeAccountFolders.identities() }.value
        guard started == generation else { return }
        let ids = found.map { AccountID(rawValue: $0) }
        folders.formUnion(ids)
        snapshotLock.withLock { snapshotFolders.formUnion(ids) }
    }

    #if DEBUG
        static func resetForTesting(folders: Set<AccountID>) {
            generation += 1
            loading = Task {}
            self.folders = folders
            snapshotLock.withLock { snapshotFolders = folders }
        }
    #endif
}
