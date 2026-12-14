import CoreDomain
import Foundation
import ModelFeature
import OpenCodeAdapter

/// The one rule for where OpenCode work may land (ADR 0039, Nachtrag 3.11.2026): an account is a
/// work target only while it stands in the user's account list, the CLI is installed and the
/// account's own home holds a login. An unlisted account, such as the retired entry of earlier
/// builds still named by a tile, a group or a policy, is never a target, whatever its home holds.
/// Reading the login databases and locating the executable touch files, so `refresh()` does that
/// off the main actor; synchronous main-actor callers (limit switch, worker choice) read the cache.
@MainActor
final class OpenCodeWorkTargets {
    struct Probe: Sendable {
        var installed: Bool
        var signedIn: Set<AccountID>
    }

    /// Thrown while the first login read has not finished: nothing is known yet, neither a missing
    /// CLI nor a missing login, so a later attempt of the same start is expected to pass.
    struct NotLoaded: LocalizedError {
        var errorDescription: String? {
            String(
                localized: "Der OpenCode-Anmeldestand wird noch gelesen; der Start wird erneut versucht.",
                bundle: .main,
            )
        }
    }

    /// Replaceable only by tests; the app keeps the one instance.
    static var shared = OpenCodeWorkTargets()

    /// False until the first read has been applied ("ungeprüft"); then it never goes back.
    private(set) var isLoaded = false
    private(set) var installed = false
    private(set) var signedIn: Set<AccountID> = []
    private var loading: Task<Void, Never>?
    private let defaults: UserDefaults
    private let probe: @Sendable ([AccountID]) -> Probe
    private let exhausted: @MainActor () -> Set<AccountID>
    private var started = 0
    private var applied = 0

    init(
        defaults: UserDefaults = .cockpit, probe: (@Sendable ([AccountID]) -> Probe)? = nil,
        exhausted: (@MainActor () -> Set<AccountID>)? = nil,
    ) {
        self.defaults = defaults
        self.exhausted = exhausted ?? {
            OpenCodeWorkTargets.passedOver(CockpitLeadRegisterModel.liveAccounts?() ?? [], now: Date())
        }
        self.probe = probe ?? { listed in
            guard OpenCodeSessionSupport.isInstalled else { return Probe(installed: false, signedIn: []) }
            return Probe(installed: true, signedIn: Set(listed.filter {
                OpenCodeSessionSupport.hasOpenCodeLogin(home: OpenCodeSessionSupport.home(for: $0))
            }))
        }
    }

    /// Reads the login state of every listed account in the background. A result older than one
    /// already applied is dropped, so an overtaken read never brings back a stale login.
    func refresh() async {
        started += 1
        let generation = started
        let listed = OpenCodeAccountStore.load(defaults).map(\.id)
        let probe = probe
        let result = await Task.detached(priority: .utility) { probe(listed) }.value
        guard generation > applied else { return }
        applied = generation
        installed = result.installed
        signedIn = result.signedIn
        isLoaded = true
    }

    /// How long the app start waits for the first read before it goes on (build 1187: a start never
    /// waits on a read without a bound). The read itself keeps running and is applied when it lands.
    static let startDeadline: Duration = .seconds(5)

    /// The one place an async path waits for the first read: the app start awaits it before the
    /// journal recovery and the scheduler run (`prepareAppOwnedWindow`), so the synchronous rule
    /// below normally never meets the unchecked state. Concurrent callers share one read. With a
    /// deadline the caller goes on once it passes; the state then stays `NotLoaded`, which every
    /// start treats as retryable, until the running read is applied.
    func ensureLoaded(within deadline: Duration? = nil) async {
        guard !isLoaded else { return }
        let load = loading ?? startLoading()
        guard let deadline else { return await load.value }
        let (ended, end) = AsyncStream<Void>.makeStream()
        let timer = Task {
            try? await Task.sleep(for: deadline)
            end.finish()
        }
        Task {
            await load.value
            end.finish()
        }
        for await _ in ended {}
        timer.cancel()
    }

    private func startLoading() -> Task<Void, Never> {
        let task = Task {
            await refresh()
            loading = nil
        }
        loading = task
        return task
    }

    func isWorkTarget(_ id: AccountID) -> Bool {
        installed && signedIn.contains(id) && OpenCodeAccountStore.load(defaults).contains { $0.id == id }
    }

    /// The work targets in the user's order.
    var accountIDs: [AccountID] {
        guard installed else { return [] }
        return OpenCodeAccountStore.load(defaults).map(\.id).filter { signedIn.contains($0) }
    }

    /// The account an OpenCode worker starts in: the named one only while it is a target, otherwise
    /// the first target in the user's order that the register does not pass over, with an open Go route
    /// (`goOpen`, TC#73) first, then one whose free limit is not reached (`OpenCodeWorkerRouting.account`).
    /// A named account stays exact. Fails with its reason before any tile exists; before the first read it
    /// throws the retryable `NotLoaded`.
    func workerAccount(
        explicit: AccountID?, limited: Set<String>, goOpen: (AccountID) -> Bool = { _ in false },
    ) throws -> AccountID {
        guard isLoaded else { throw NotLoaded() }
        guard installed else { throw OpenCodeSessionError.executableMissing }
        if let explicit {
            guard isWorkTarget(explicit) else { throw OrchestratorActionError.openCodeAccountMissing }
            return explicit
        }
        let ids = accountIDs
        guard !ids.isEmpty else { throw OrchestratorActionError.openCodeAccountMissing }
        guard let chosen = OpenCodeWorkerRouting.account(
            ids.map(\.rawValue.uuidString), preferred: nil, limited: limited,
            exhausted: Set(exhausted().map(\.rawValue.uuidString)),
            goOpen: Set(ids.filter(goOpen).map(\.rawValue.uuidString)),
        ), let account = ids.first(where: { $0.rawValue.uuidString == chosen })
        else {
            throw WorkerUnavailable(
                reason: "Kein OpenCode-Konto ist gerade für einen automatischen Start frei (weder ein "
                    + "Gratismodell noch die Go-Route offen). Nichts gestartet.",
            )
        }
        return account
    }

    /// The OpenCode accounts no automatic start lands on by the register's live figures
    /// (`registryAccounts`): none of the account's routes is open. A free limit closes the free
    /// models; a used-up allowance, the reserve or the switch threshold close the Go route. One of
    /// the two alone leaves the other route, so the account stays a target.
    nonisolated static func passedOver(_ accounts: [RegistryAccount], now: Date) -> Set<AccountID> {
        Set(accounts.filter { account in
            account.provider == WorkerProvider.opencode.rawValue
                && ([OpenCodeWorkerRouting.goModel] + account.models).allSatisfy {
                    AccountBalancer.rank([account], model: $0, now: now).isEmpty
                }
        }.map(\.id))
    }

    /// What still names an account and therefore keeps the entry of earlier builds listed while it is
    /// retired: tiles, the orchestrator, every fallback group member and both sides of each policy.
    /// Kept, it is a normal account the user sees and may remove; it is never silently a target.
    static func references(
        sessions: [AccountID], orchestrator: AccountID?, groups: [CockpitAccountFallbackGroup],
        policies: [CockpitAccountExhaustionFallbackPolicy?],
    ) -> Set<AccountID> {
        var ids = Set(sessions).union(groups.flatMap(\.accountIDs))
        ids.formUnion(policies.compactMap(\.self).flatMap { [$0.sourceAccountID, $0.targetAccountID] })
        if let orchestrator {
            ids.insert(orchestrator)
        }
        return ids
    }
}
