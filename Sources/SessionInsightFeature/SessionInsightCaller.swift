import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// What an MCP helper knows about the session that called it.
public struct SessionInsightHints: Codable, Equatable, Sendable {
    /// The tile ID a Claude tile passes to its helper.
    public var sessionID: String?
    /// The helper's parent processes; a Claude tile's process is one of them.
    public var processAncestors: [Int32]
    /// The account a Codex app-server passes to its helpers.
    public var accountID: String?
    /// The folder the agent named (`cwd`). A helper that knows its tile adds its own folder, the
    /// tile's; a shared app-server's folder is no session's and never stands in for it.
    public var workingDirectory: String?

    public init(sessionID: String?, processAncestors: [Int32], accountID: String?, workingDirectory: String?) {
        self.sessionID = sessionID
        self.processAncestors = processAncestors
        self.accountID = accountID
        self.workingDirectory = workingDirectory
    }
}

/// The calling session among the published ones.
public struct SessionInsightCaller: Equatable, Sendable {
    public enum Certainty: Equatable, Sendable {
        /// By the tile ID or the tile's process.
        case exact
        /// The only session of the account in the folder the agent named: a Codex app-server serves
        /// all sessions of its account, so the account alone names none of them.
        case folder
        /// Several sessions of the account work in that folder; the one with a running turn is a guess.
        case guessed
    }

    /// Two scopes naming the same process identity: nobody is the owner. This is a refusal, not a
    /// guess; a caller that names its tile explicitly does not need process attribution.
    public enum OwnershipAmbiguity: Equatable, Sendable {
        case process(processIdentifier: Int32, sessionIDs: [String])

        public var reason: String {
            switch self {
            case let .process(pid, ids):
                "Prozess \(pid) gehört zugleich zu \(ids.joined(separator: ", "))."
            }
        }
    }

    public let entry: SessionInsightEntry
    public let certainty: Certainty

    public init(entry: SessionInsightEntry, certainty: Certainty) {
        self.entry = entry
        self.certainty = certainty
    }

    /// Whether a note may go out under this caller's name: never on a guess.
    public var mayWrite: Bool {
        certainty != .guessed
    }

    /// Execution needs a bound session or process; a caller-named directory is attribution only.
    public var mayControl: Bool {
        certainty == .exact
    }

    /// Cross-project parent attribution needs the helper's bound tile/process, not caller-supplied CWD.
    public func matchesNativeSource(_ caller: OrchestratorMessageCaller) -> Bool {
        mayControl && caller.isManaged && entry.id.lowercased() == caller.sessionID
            && entry.accountID?.lowercased() == caller.accountID && entry.nativeThreadID == caller.threadID
            && Self.standardized(entry.workingDirectory) == Self.standardized(caller.cwd)
    }

    /// Tile ID first, then the tile's process among the ancestors, then account and folder. Without
    /// a folder that lies in a session of the account there is no caller: guessing by account alone
    /// once took a session of another project for the caller.
    public static func resolve(_ hints: SessionInsightHints, in entries: [SessionInsightEntry]) -> Self? {
        if let named = hints.sessionID?.lowercased() {
            return entries.first { $0.id.lowercased() == named }.map { .init(entry: $0, certainty: .exact) }
        }
        if processAmbiguity(hints, in: entries) != nil {
            return nil
        }
        let ancestors = Set(hints.processAncestors)
        if let owner = entries.first(where: { $0.process.map(ancestors.contains) == true }) {
            return .init(entry: owner, certainty: .exact)
        }
        guard let account = hints.accountID?.lowercased(), let folder = hints.workingDirectory else { return nil }
        let inFolder = innermost(entries.filter {
            $0.accountID?.lowercased() == account && $0.processRunning != false
        }, holding: folder)
        guard let first = inFolder.first else { return nil }
        guard inFolder.count > 1 else { return .init(entry: first, certainty: .folder) }
        // The call came from a running turn; the snapshot may still show it ready, so it stays a guess.
        return .init(entry: inFolder.first { $0.status == "working" } ?? first, certainty: .guessed)
    }

    /// A shared app-server can start helpers for several tiles. When more than one published
    /// session names the same process, process ancestry proves no owner: the action is refused
    /// instead of taking the first session.
    public static func processAmbiguity(
        _ hints: SessionInsightHints, in entries: [SessionInsightEntry],
    ) -> OwnershipAmbiguity? {
        guard hints.sessionID == nil else { return nil }
        let ancestors = Set(hints.processAncestors)
        let owners = entries.filter { $0.process.map(ancestors.contains) == true }
        guard owners.count > 1, let pid = owners.compactMap(\.process).first else { return nil }
        return .process(processIdentifier: pid, sessionIDs: owners.map(\.id).sorted())
    }

    /// The entries whose folder holds `folder`, only the innermost: a worktree inside the main
    /// checkout's folder belongs to its own session.
    static func innermost(_ entries: [SessionInsightEntry], holding folder: String) -> [SessionInsightEntry] {
        let inner = standardized(folder)
        let holding = entries.map { ($0, standardized($0.workingDirectory)) }.filter { contains(base: $0.1, inner) }
        let depth = holding.map(\.1.count).max()
        return holding.filter { $0.1.count == depth }.map(\.0)
    }

    /// Whether `folder` is `root` or lies inside it.
    public static func contains(_ root: String, _ folder: String?) -> Bool {
        guard let folder else { return false }
        return contains(base: standardized(root), standardized(folder))
    }

    private static func contains(base: String, _ inner: String) -> Bool {
        inner == base || inner.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// Resolves symbolic links, which reads the file system: never on the main actor. Foundation
    /// drops "/private" from an existing path but not from a missing one (a folder the agent names
    /// before creating it), so it is dropped from every path alike.
    public static func standardized(_ path: String) -> String {
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return resolved.hasPrefix("/private/") ? String(resolved.dropFirst("/private".count)) : resolved
    }
}

/// Which sessions `cockpit_sessions` lists.
public enum SessionInsightScope: String, Sendable {
    case project
    case all

    /// The caller's project, or the one project whose folder the caller names; nil when neither
    /// says which. For read-only listings `repository` (Git's common directory of a folder) also
    /// attributes a linked worktree outside every session folder to the one project sharing its
    /// repository; control authorization never passes it.
    public static func projectID(
        caller: SessionInsightCaller?, workingDirectory: String?, entries: [SessionInsightEntry],
        repository: ((String) -> String?)? = nil,
    ) -> String? {
        if let caller {
            return caller.entry.projectID
        }
        let owners = Set(entries.filter { SessionInsightCaller.contains($0.workingDirectory, workingDirectory) }
            .map(\.projectID))
        guard owners.isEmpty, let repository, let workingDirectory,
              let shared = repository(workingDirectory) else { return owners.count == 1 ? owners.first : nil }
        // One Git call per distinct session folder; a folder without Git names no repository.
        let folders = Dictionary(grouping: entries, by: \.workingDirectory)
        let sharing = Set(folders.filter { repository($0.key) == shared }.values.joined().map(\.projectID))
        return sharing.count == 1 ? sharing.first : nil
    }
}
