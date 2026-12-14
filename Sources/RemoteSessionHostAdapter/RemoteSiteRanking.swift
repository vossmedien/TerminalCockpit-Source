import Foundation

/// Where a new worker starts: this Mac or a site by name.
public enum PlacementTarget: Equatable, Sendable {
    case local
    case site(String)
}

/// The order in which a new worker tries the Macs (delegation 8a026ada, user 22.11.2026: spread by load
/// and task, no Mac at 100 % while another has room). This Mac counts like any site. Hosts under the
/// target come first, least busy first; this Mac gets a small bonus because a remote start costs a
/// sync. Then sites without a reading (their own probe decides), then hosts at or over the target,
/// least busy first. The list ends at `.local`, which always starts. `RemotePlacementPolicy` stays
/// the hard admission right before a remote start.
public enum RemoteSiteRanking {
    public static let target = 0.8
    public static let localBonus = 0.1
    /// This Mac in logs and on the tile.
    public static let localName = "Dev-Mac"

    public struct Load: Equatable, Sendable {
        public let name: String
        /// Share of CPU in use, 0…1; nil when unknown.
        public let cpuBusy: Double?
        /// Game mode, at its session limit or unreachable: it takes nothing now.
        public let full: Bool

        public init(name: String, cpuBusy: Double?, full: Bool = false) {
            self.name = name
            self.cpuBusy = cpuBusy
            self.full = full
        }
    }

    /// `sites` are those the worker's class and the switches allow, in the class's preference order.
    /// An unknown reading of this Mac counts as fully busy, so the sites are tried first as before.
    public static func order(
        local: Double?, sites: [Load], target: Double = target, localBonus: Double = localBonus,
    ) -> [PlacementTarget] {
        struct Entry {
            let target: PlacementTarget
            let busy: Double?
            let effective: Double
            let preference: Int
        }
        let localBusy = local.map { max(0, min(1, $0)) } ?? 1
        // Without a reading of this Mac no bonus: every site under the hard limit still comes first.
        let localEffective = local == nil ? 1 : max(0, localBusy - localBonus)
        var entries = sites.enumerated().filter { !$0.element.full }.map { index, load in
            Entry(target: .site(load.name), busy: load.cpuBusy, effective: load.cpuBusy ?? 1, preference: index)
        }
        entries.append(Entry(
            target: .local, busy: localBusy, effective: localEffective, preference: sites.count,
        ))
        let ranked: (Entry, Entry) -> Bool = { ($0.effective, $0.preference) < ($1.effective, $1.preference) }
        let under = entries.filter { ($0.busy ?? 1) < target && $0.busy != nil }.sorted(by: ranked)
        let unknown = entries.filter { $0.busy == nil }.sorted { $0.preference < $1.preference }
        let over = entries.filter { ($0.busy ?? 0) >= target }.sorted(by: ranked)
        let all = (under + unknown + over).map(\.target)
        guard let end = all.firstIndex(of: .local) else { return all + [.local] }
        return Array(all[...end])
    }

    /// One log line: every reading and the choice, e.g. `Dev-Mac 98 %, Inhouse 12 % → Inhouse`.
    public static func describe(local: Double?, sites: [Load], chosen: String) -> String {
        func percent(_ value: Double?) -> String {
            value.map { "\(Int(($0 * 100).rounded())) %" } ?? "?"
        }
        let readings = [localName + " " + percent(local)] + sites.map { load in
            load.name + " " + (load.full ? "voll" : percent(load.cpuBusy))
        }
        return readings.joined(separator: ", ") + " → " + chosen
    }
}

/// The one command that signs an account in on a site (ADR 0063 §6): the token is created there and
/// stays in that Mac's keychain; nothing is copied. SSH sees the login keychain locked, so the command
/// unlocks it first (the user types the password there).
public enum RemoteSignIn {
    /// `configurationDirectory` is Claude's account folder, or OpenCode's account home.
    public static func command(
        site: RemoteHostSite, configurationDirectory: String, runtime: RemoteRuntime = .claude,
    ) -> String {
        guard runtime == .claude else { return openCodeCommand(site: site, home: configurationDirectory) }
        let plain = !configurationDirectory.contains { "\"$`\\'\n".contains($0) }
        let folder = plain
            ? "\"" + configurationDirectory + "\""
            : RemoteCommandRunner.shellQuoted(configurationDirectory)
        let inner = "security unlock-keychain ~/Library/Keychains/login.keychain-db && "
            + "CLAUDE_CONFIG_DIR=\(folder) /bin/zsh -lc \"claude auth login\""
        return "ssh -t \(site.destination) " + RemoteCommandRunner.shellQuoted(inner)
    }

    /// OpenCode keeps its sign-in in the account home's database, no keychain: the login shell there
    /// finds `opencode`, which then runs with the home and XDG folders of the account, as here
    /// (`OpenCodeDeviceLogin`).
    static func openCodeCommand(site: RemoteHostSite, home: String) -> String {
        let quoted = RemoteCommandRunner.shellQuoted
        let folders = [
            "HOME": home, "XDG_CONFIG_HOME": home + "/.config", "XDG_DATA_HOME": home + "/.local/share",
            "XDG_CACHE_HOME": home + "/.cache", "XDG_STATE_HOME": home + "/.local/state",
        ]
        let assignments = folders.keys.sorted().map { $0 + "=" + quoted(folders[$0] ?? "") }.joined(separator: " ")
        let login = "exec env \(assignments) opencode auth login opencode --method device --standalone"
        return "ssh -t \(site.destination) " + quoted("/bin/zsh -lc " + quoted(login))
    }
}

/// When a missing sign-in goes to the inbox (delegation 8a026ada): once per site and account, again a
/// day later if the site still refuses (the inbox archives the first entry after a day, and a worker
/// must never fall back silently), and anew after the site answered signed in once. `markers` maps a
/// site and account to the time of its last entry.
public enum RemoteSignInReminder {
    public static let interval: TimeInterval = 24 * 60 * 60

    /// The id of the entry to post now, or nil; `markers` is updated either way.
    public static func entry(
        _ marker: String, missing: Bool, markers: inout [String: Double], now: Date = Date(),
    ) -> String? {
        guard missing else {
            markers[marker] = nil
            return nil
        }
        if let last = markers[marker], now.timeIntervalSince1970 - last < interval {
            return nil
        }
        markers[marker] = now.timeIntervalSince1970
        // The time, not the day: a sign-out after a sign-in on the same day is a new entry.
        return marker + "|" + String(Int(now.timeIntervalSince1970))
    }
}
