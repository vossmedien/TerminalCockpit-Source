import AccountFeature
import AccountRuntimeAdapter
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import TerminalAPI
import TerminalHostRuntimeAdapter

/// Composes the existing tile/host and native CLI with the app-owned credential provider.
@MainActor
enum ClaudeAPISessionSupport {
    struct Binding: Codable, Sendable, Equatable {
        let tileID: UUID
        let accountID: AccountID
        let executable: URL
        let sessionID: UUID
        var usesExecutableRevision: Bool?
        /// Version 1 also binds an explicit default (`workspaceID == nil`); absent means unverified legacy.
        var workspaceVersion: Int?
        var workspaceID: String?
        /// True: the helper socket names the conversation too (new granted starts); absent means legacy.
        var sessionScopedSocket: Bool?
    }

    private static let bindingsKey = "cockpit.claude.api-keyhelper-bindings"
    private static var helpers: [UUID: (Binding, ClaudeAPIKeyHelper)] = [:]
    /// The binding and helper a fresh start replaced, kept (the binding also on disk) until that tile's
    /// next replacement or its resume: the source runtime keeps its key until it is stopped, and a failed
    /// switch can resume it, also after an app restart (`restoreHelpers`).
    private static var superseded: [UUID: (Binding, ClaudeAPIKeyHelper?)] = [:]
    private static let supersededKey = "cockpit.claude.api-keyhelper-superseded"

    static func configuration(
        request: ClaudeSessionLaunchRequest, executable: URL, environment: [String: String],
        accountID: AccountID, tileID: SessionID,
    ) async throws -> TerminalLaunchConfiguration {
        let (binding, replacesStale) = try await prepareBinding(
            request: request, executable: executable, accountID: accountID, tileID: tileID,
        )
        let helper = try prepareHelper(binding, replacing: replacesStale)
        let configuration = try ClaudeAPIConsolePlanner().makeConfiguration(
            for: request, executable: binding.executable, environment: environment, keyHelper: helper.command,
            tileID: tileID.rawValue, workspaceID: binding.workspaceID,
        )
        var bindings = loadBindings()
        bindings.removeAll { $0.tileID == binding.tileID }
        bindings.append(binding)
        try UserDefaults.cockpit.set(JSONEncoder().encode(bindings), forKey: bindingsKey)
        return configuration
    }

    private static func prepareBinding(
        request: ClaudeSessionLaunchRequest, executable: URL, accountID: AccountID, tileID: SessionID,
    ) async throws -> (Binding, replacesStale: Bool) {
        let stored = loadBindings().first { $0.tileID == tileID.rawValue }
        let isNew = request.start == .new(request.start.sessionID)
        let manual = CockpitResourceComposition.shared.manualStarts.contains(tileID)
        let automatic = try admitNewStart(isNew: isNew, manual: manual, tile: tileID, account: accountID)
        // The user's own new conversation (A -> subscription -> A) begins afresh too; it still confirms.
        let previous = currentBinding(
            stored, tile: tileID, account: accountID, session: request.start.sessionID,
            fresh: automatic || (isNew && manual),
        )
        try requireOriginalBinding(previous, request: request, accountID: accountID, tileID: tileID)
        let accounts = ClaudeAccountsController.shared
        try await accounts.requireAPIKey(accountID)
        _ = try await Task.detached { try ClaudeAuth.prepareDirectory(accountID: accountID.rawValue) }.value
        guard CockpitPersistentTerminals.isEnabled else {
            throw NativeControlError("Claude-API-Sessions benötigen den aktivierten persistenten Terminalhost.")
        }
        guard let account = accounts.account(accountID), account.isAPI else { throw CancellationError() }
        let workspace = try workspaceID(
            previous: previous, selected: account.workspaceID, confirmBound: isNew,
        ) { selected in
            confirmsWorkspace(manual: manual, automatic: automatic) {
                ClaudeAPISession.confirm(
                    account: account, model: request.model ?? "", directory: request.workingDirectory,
                    workspaceID: selected,
                )
            }
        }
        try await accounts.requireAPIKey(accountID)
        guard loadBindings().first(where: { $0.tileID == tileID.rawValue }) == stored else {
            throw NativeControlError("Die Claude-API-Session wurde während der Bestätigung geändert.")
        }
        try requireOriginalBinding(previous, request: request, accountID: accountID, tileID: tileID)
        let resolved = executable.resolvingSymlinksInPath()
        let binding = Binding(
            tileID: tileID.rawValue, accountID: accountID, executable: resolved, sessionID: request.start.sessionID,
            usesExecutableRevision: previous?.executable == resolved ? previous?.usesExecutableRevision : true,
            workspaceVersion: 1, workspaceID: workspace,
            sessionScopedSocket: previous?.sessionID == request.start.sessionID ? previous?.sessionScopedSocket : true,
        )
        return (binding, stored != nil && previous == nil)
    }

    /// The binding this start continues. A granted fresh start begins a new conversation, so whatever the
    /// tile was bound to (another account, or an old conversation on this one) is superseded. A resume of
    /// the conversation a failed switch superseded takes that binding back.
    static func currentBinding(
        _ stored: Binding?, tile: SessionID, account: AccountID, session: UUID, fresh: Bool,
    ) -> Binding? {
        guard let stored, stored.accountID != account || stored.sessionID != session else { return stored }
        if fresh {
            return nil
        }
        guard let earlier = supersededBinding(tile.rawValue), earlier.accountID == account,
              earlier.sessionID == session else { return stored }
        return earlier
    }

    static func requireOriginalBinding(
        _ previous: Binding?, request: ClaudeSessionLaunchRequest, accountID: AccountID, tileID: SessionID,
    ) throws {
        guard request.extraEnvironment[ClaudeUsageBridge.accountVariable] == accountID.rawValue.uuidString,
              request.extraEnvironment[ClaudeUsageBridge.tileVariable] == tileID.rawValue.uuidString,
              request.configurationDirectory?.standardizedFileURL
              == ClaudeAuth.accountsDirectory(accountID: accountID.rawValue).standardizedFileURL,
              previous.map({ $0.tileID == tileID.rawValue && $0.accountID == accountID
                      && $0.sessionID == request.start.sessionID }) ?? true
        else { throw NativeControlError("Die gespeicherte Claude-API-Bindung passt nicht zu dieser Session.") }
    }

    static func workspaceID(
        previous: Binding?, selected: String?, confirmBound: Bool = false, confirm: (String?) -> Bool,
    ) throws -> String? {
        let workspace: String?
        if let version = previous?.workspaceVersion {
            guard version == 1 else { throw NativeControlError("Die Claude-API-Workspacebindung ist unbekannt.") }
            workspace = previous?.workspaceID
            if !confirmBound {
                return workspace
            }
        } else {
            workspace = selected
        }
        guard confirm(workspace) else { throw CancellationError() }
        return workspace
    }

    /// Reattach can retain the presentation process across app restart. Recreate only keyhelpers
    /// for actual retained tiles, preserving their account and native thread; never start work here.
    static func restoreHelpers() async {
        let bindings = loadBindings()
        let retained = await Task.detached {
            bindings.filter { (try? HostSessionLookup.processIdentifier(for: hostKey($0.tileID))) != nil }
        }.value
        for binding in retained where ClaudeAccountsController.shared.account(binding.accountID)?.isAPI == true {
            _ = try? prepareHelper(binding)
        }
        // A superseded conversation whose tile still runs keeps listening beside it on its own socket.
        for (tile, earlier) in loadSuperseded() where retained.contains(where: { $0.tileID == tile })
            && ClaudeAccountsController.shared.account(earlier.accountID)?.isAPI == true {
            superseded[tile] = (earlier, try? makeHelper(earlier))
        }
    }

    /// `replacing`: a granted fresh start superseded the tile's binding; its helper (own socket) stays
    /// alive in `superseded`. A resume of that superseded conversation takes its helper back.
    private static func prepareHelper(_ binding: Binding, replacing: Bool = false) throws -> ClaudeAPIKeyHelper {
        if replacing, let stored = loadBindings().first(where: { $0.tileID == binding.tileID }) {
            let live = helpers[binding.tileID].flatMap { held in
                held.0.accountID == stored.accountID && held.0.sessionID == stored.sessionID ? held.1 : nil
            }
            superseded[binding.tileID] = (stored, live)
            saveSuperseded(binding.tileID, stored)
            helpers[binding.tileID] = nil
        } else if let earlier = supersededBinding(binding.tileID), earlier.accountID == binding.accountID,
                  earlier.sessionID == binding.sessionID, helpers[binding.tileID]?.0.sessionID != binding.sessionID {
            helpers[binding.tileID] = superseded[binding.tileID]?.1.map { (earlier, $0) }
            superseded[binding.tileID] = nil
            saveSuperseded(binding.tileID, nil)
        }
        if let existing = helpers[binding.tileID] {
            guard existing.0.tileID == binding.tileID, existing.0.accountID == binding.accountID,
                  existing.0.sessionID == binding.sessionID else {
                throw NativeControlError("Die gespeicherte Claude-API-Bindung passt nicht zu dieser Session.")
            }
            if existing.0.executable == binding.executable,
               existing.0.usesExecutableRevision == binding.usesExecutableRevision {
                return existing.1
            }
        }
        let helper = try makeHelper(binding)
        helpers[binding.tileID] = (binding, helper)
        return helper
    }

    private static func makeHelper(_ binding: Binding) throws -> ClaudeAPIKeyHelper {
        let id = binding.accountID, host = hostKey(binding.tileID)
        return try ClaudeAPIKeyHelper(
            identity: binding.tileID, sessionID: binding.sessionID, accountID: id.rawValue,
            nativeExecutable: binding.executable,
            usesExecutableRevision: binding.usesExecutableRevision == true,
            sessionScoped: binding.sessionScopedSocket == true,
            root: { try HostSessionLookup.processIdentifier(for: host) },
            key: { await ClaudeAPIKeychain().read(accountID: id) },
        )
    }

    private static func supersededBinding(_ tile: UUID) -> Binding? {
        superseded[tile]?.0 ?? loadSuperseded()[tile]
    }

    private static func loadSuperseded() -> [UUID: Binding] {
        let list = UserDefaults.cockpit.data(forKey: supersededKey)
            .flatMap { try? JSONDecoder().decode([Binding].self, from: $0) } ?? []
        return Dictionary(list.map { ($0.tileID, $0) }) { _, last in last }
    }

    private static func saveSuperseded(_ tile: UUID, _ binding: Binding?) {
        var list = loadSuperseded()
        list[tile] = binding
        if let data = try? JSONEncoder().encode(Array(list.values)) {
            UserDefaults.cockpit.set(data, forKey: supersededKey)
        }
    }

    private nonisolated static func hostKey(_ id: UUID) -> String {
        "session-\(id.uuidString)"
    }

    private static func loadBindings() -> [Binding] {
        UserDefaults.cockpit.data(forKey: bindingsKey)
            .flatMap { try? JSONDecoder().decode([Binding].self, from: $0) } ?? []
    }
}
