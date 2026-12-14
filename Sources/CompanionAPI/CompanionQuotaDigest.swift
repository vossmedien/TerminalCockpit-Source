import Foundation

/// The quota of every account as the web dashboard's `usage` rows carry it (TC#131): one entry per
/// account, every window that applies now, its remaining share and its reset. The Mac fills it from the
/// same rows as the dashboard; the iPhone only reads it (`CompanionQuotaPicture`).
///
/// Travels inside `CompanionOrchestratorSnapshot` like the completion digest: a new item kind would make
/// an older iPhone drop the whole state-zone read, an unknown optional field is ignored.
/// Carries the account's own ID and its alias, nothing else that identifies an account.
public struct CompanionQuotaDigest: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        /// "5 Std.", "Woche" or a model window's name.
        public let label: String
        /// Remaining share 0...1.
        public let remaining: Double
        public let resetsAt: Date?

        public init(label: String, remaining: Double, resetsAt: Date?) {
            self.label = label
            self.remaining = remaining
            self.resetsAt = resetsAt
        }
    }

    public struct Account: Codable, Equatable, Identifiable, Sendable {
        /// The Cockpit's account ID, lowercased.
        public let id: String
        public let alias: String
        public let provider: String
        public let inUse: Bool
        /// Empty for an account billed by use.
        public let windows: [Window]

        public init(id: String, alias: String, provider: String, inUse: Bool, windows: [Window]) {
            self.id = id
            self.alias = alias
            self.provider = provider
            self.inUse = inUse
            self.windows = windows
        }
    }

    /// When the Mac read the rows; the iPhone shows it as "Stand". Named like every read time the mirror
    /// pacing treats as aging (`CompanionMirrorMaterial`): it alone never rewrites the record.
    public let observedAt: Date
    public let accounts: [Account]

    public init(observedAt: Date, accounts: [Account]) {
        self.observedAt = observedAt
        self.accounts = accounts
    }
}

/// The iPhone's reading of a digest, word for word the web's `quotaOf` (CockpitWeb `web/src/lib/quota.ts`),
/// so "N frei · M im Limit" agrees on both.
public struct CompanionQuotaPicture: Equatable, Sendable {
    /// free: usable. low: under a fifth left. out: at its limit.
    public enum Tone: Equatable, Sendable {
        case free
        case low
        case out
    }

    public struct Window: Equatable, Sendable {
        public let label: String
        /// Share that is left, 0...100; a window with any rest reads at least 1.
        public let percent: Int
        public let tone: Tone
        /// Seconds to the reset, while it lies ahead.
        public let resetsIn: TimeInterval?
    }

    public struct Account: Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let inUse: Bool
        public let windows: [Window]
        /// The window with the least left decides whether the account can work.
        public let tight: Window
    }

    public struct Group: Equatable, Sendable {
        public let provider: String
        public let accounts: [Account]
    }

    /// Accounts with a quota window, by provider, in the Mac's order.
    public let groups: [Group]
    /// Accounts without a window (billed by use).
    public let unmetered: [String]
    public let free: Int
    public let out: Int

    public init(_ digest: CompanionQuotaDigest, now: Date) {
        var groups: [Group] = []
        var unmetered: [String] = []
        for account in digest.accounts {
            let windows = account.windows.filter(\.remaining.isFinite).map { Self.window($0, now: now) }
            // The first of the smallest, as the web's stable sort picks it.
            guard let tight = windows.min(by: { $0.percent < $1.percent }) else {
                unmetered.append(account.alias)
                continue
            }
            let read = Account(
                id: account.id,
                name: account.alias,
                inUse: account.inUse,
                windows: windows,
                tight: tight,
            )
            if let index = groups.firstIndex(where: { $0.provider == account.provider }) {
                groups[index] = Group(provider: account.provider, accounts: groups[index].accounts + [read])
            } else {
                groups.append(Group(provider: account.provider, accounts: [read]))
            }
        }
        let accounts = groups.flatMap(\.accounts)
        self.groups = groups
        self.unmetered = unmetered
        out = accounts.count { $0.tight.tone == .out }
        free = accounts.count - out
    }

    private static func window(_ window: CompanionQuotaDigest.Window, now: Date) -> Window {
        let share = window.remaining
        // From the share itself, not from the rounded number: 0.4 % left is tight, not at its limit.
        let percent = share > 0 ? max(1, Int((min(1, share) * 100).rounded())) : 0
        let tone: Tone = share <= 0 ? .out : share < 0.2 ? .low : .free
        let left = window.resetsAt.map { $0.timeIntervalSince(now) }
        return Window(label: window.label, percent: percent, tone: tone, resetsIn: left.flatMap { $0 > 0 ? $0 : nil })
    }
}
