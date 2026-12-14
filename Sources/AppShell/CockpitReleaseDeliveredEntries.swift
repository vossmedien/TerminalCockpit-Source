import BoardFeature
import CoreDomain
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import ReleaseChannelFeature

/// TC#346: queue entries the base already delivered leave the release queue by themselves. On 11.12.2026 eight
/// entries of 06./07.12. still waited: four commits already in `origin/main`, the rest of tickets closed after
/// their content came in another way. Only proven facts retire an entry; an unknown read keeps it.
enum CockpitReleaseDeliveredEntries {
    static let actor = "cockpit:release-queue-watch"

    /// What Git and the board prove about one queued entry.
    struct Facts: Equatable, Sendable {
        /// The entry's commit is an ancestor of the base.
        var commitInBase = false
        /// Every commit of the entry's branch has a patch-equivalent commit in the base (`git cherry`).
        var patchesInBase = false
        /// The board tickets the entry is bound to (`tickets(of:repository:bindings:)`); empty when nothing binds one.
        var tickets: Set<Int> = []
    }

    /// The tickets an entry is bound to, first match wins: the ticket its branch names (`…board-<n>…`), the
    /// board binding of the delegation its worker branch names (`cockpit/<provider>-<id>`) in this repository,
    /// else the tickets the lead's acceptance names (`TC#320`, `#320`). The last covers entries whose binding
    /// left the book (`keptBound`) or never existed, like `9b0d84ed0` on `cockpit/claude-6a9436e0` (TC#346).
    /// The acceptance is free text: a ticket it merely mentions ("Folge von #200") binds the entry as well, so an
    /// entry retires by it only once every ticket it names is closed.
    static func tickets(
        of entry: ReleaseQueueEntry, repository: String?, mark: String? = nil, bindings: BoardLeadReservations,
    ) -> Set<Int> {
        if let ticket = ticket(ofBranch: entry.branch) {
            return [ticket]
        }
        if let repository, let delegation = delegation(ofBranch: entry.branch) {
            let bound = bindings.entries.filter {
                $0.delegationID == delegation && $0.boundAt != nil
                    && $0.reference.repository.lowercased() == repository
            }
            if !bound.isEmpty {
                return Set(bound.map(\.reference.number))
            }
        }
        return tickets(ofAcceptance: entry.acceptedBy, mark: mark)
    }

    /// The initials of a repository's name words from its slug or remote URL, `vossmedien/TerminalCockpit` or
    /// `git@github.com:vossmedien/TerminalCockpit.git` → `TC`; nil below two letters. The board slug is lowercase.
    static func mark(ofRepository slug: String) -> String? {
        var name = slug.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? slug
        if name.lowercased().hasSuffix(".git") {
            name.removeLast(4)
        }
        var initials = ""
        var previous: Character = "-"
        for character in name {
            if character.isLetter, character.isUppercase || !previous.isLetter {
                initials.append(Character(character.uppercased()))
            }
            previous = character
        }
        return initials.count >= 2 ? initials : nil
    }

    /// The delegation a Cockpit worker branch names: its last dash segment when that is an 8-digit hex ID.
    static func delegation(ofBranch branch: String) -> String? {
        guard branch.hasPrefix("cockpit/"), let last = branch.split(separator: "-").last, last.count == 8,
              last.allSatisfy(\.isHexDigit), !branch.dropFirst("cockpit/".count).contains("/")
        else { return nil }
        return String(last).lowercased()
    }

    /// The tickets of this repository a lead's acceptance names: `#<n>`, or `<mark>#<n>` with this repository's
    /// project mark (`TC#320` for TerminalCockpit). A foreign reference (`owner/repo#12`, `adpilot#5`, `AP#5`)
    /// names none.
    static func tickets(ofAcceptance text: String, mark: String?) -> Set<Int> {
        let pattern = #"(?<![\w/#])(?:[A-Z]{1,4})?#[0-9]{1,6}(?![\w])"#
        var tickets: Set<Int> = []
        var rest = text.startIndex ..< text.endIndex
        while let found = text.range(of: pattern, options: .regularExpression, range: rest) {
            let parts = text[found].split(separator: "#", omittingEmptySubsequences: false)
            if let prefix = parts.first, prefix.isEmpty || String(prefix) == mark,
               let number = parts.last.flatMap({ Int($0) }) {
                tickets.insert(number)
            }
            rest = found.upperBound ..< text.endIndex
        }
        return tickets
    }

    /// The ticket a Cockpit board branch names, e.g. `cockpit/antigravity-board-147-1d65…` → 147; `board-` starts
    /// a path or dash segment and the number ends one, so `dashboard-12` or `board-12x` name no ticket.
    static func ticket(ofBranch branch: String) -> Int? {
        guard let range = branch.range(of: #"(^|[/-])board-[0-9]+(-|/|$)"#, options: .regularExpression)
        else { return nil }
        let digits = branch[range].split(separator: "board-", maxSplits: 1).last?.prefix { $0.isNumber }
        return digits.flatMap { Int($0) }
    }

    /// The reason per entry ID for each entry to retire: its commit or its patches are in the base, or every
    /// ticket it is bound to is closed. A closed ticket retires only its own entries, never one its branch merely
    /// contains.
    static func reasons(_ facts: [String: Facts], closedTickets: Set<Int>) -> [String: String] {
        var reasons: [String: String] = [:]
        for (id, fact) in facts {
            if fact.commitInBase {
                reasons[id] = "Commit liegt in der Basis"
            } else if fact.patchesInBase {
                reasons[id] = "Inhalt liegt in der Basis"
            } else if !fact.tickets.isEmpty, fact.tickets.isSubset(of: closedTickets) {
                let names = fact.tickets.sorted().map { "#\($0)" }.joined(separator: ", ")
                reasons[id] = fact.tickets.count == 1
                    ? "Ticket \(names) ist geschlossen" : "Tickets \(names) sind geschlossen"
            }
        }
        return reasons
    }

    /// Reads the facts of every queued entry through Git; an entry whose commit Git cannot read is left out.
    static func facts(
        _ queue: [ReleaseQueueEntry], base: String, root: URL, executor: any GitCommandExecuting,
        repository: String? = nil, mark: String? = nil, bindings: BoardLeadReservations = .init(),
    ) async -> [String: Facts] {
        let queued = queue.filter { $0.status == .queued }
        var facts: [String: Facts] = [:]
        for entry in queued {
            guard await git(["cat-file", "-e", entry.commit + "^{commit}"], root, executor)?.status == 0 else {
                continue
            }
            var fact = Facts(tickets: tickets(of: entry, repository: repository, mark: mark, bindings: bindings))
            fact.commitInBase = await git(["merge-base", "--is-ancestor", entry.commit, base], root, executor)?
                .status == 0
            if !fact.commitInBase, let cherry = await git(["cherry", base, entry.commit], root, executor),
               cherry.status == 0 {
                let lines = (String(bytes: cherry.stdout, encoding: .utf8) ?? "").split(separator: "\n")
                fact.patchesInBase = !lines.isEmpty && lines.allSatisfy { $0.hasPrefix("- ") }
            }
            facts[entry.id] = fact
        }
        return facts
    }

    /// An explicit `base` of `.cockpit/release.json`, else `origin/HEAD`, else the first fallback that exists.
    static func base(root: URL, executor: any GitCommandExecuting) async -> String? {
        if let configuration = try? ReleaseChannelConfiguration.load(projectRoot: root), configuration.baseIsExplicit {
            return configuration.base
        }
        if let head = await git(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], root, executor),
           head.status == 0,
           let ref = ReleaseBaseBranch.remoteRef(symbolicRef: String(bytes: head.stdout, encoding: .utf8) ?? "") {
            return ref
        }
        for ref in ReleaseBaseBranch.fallbacks
            where await git(["rev-parse", "--verify", "--quiet", ref + "^{commit}"], root, executor)?.status == 0 {
            return ref
        }
        return nil
    }

    static var bindingsFile: URL {
        OpenCodeSessionSupport.applicationSupport.appending(path: "board-lead-bindings.json")
    }

    private static func git(
        _ arguments: [String], _ root: URL, _ executor: any GitCommandExecuting,
    ) async -> GitCommandResult? {
        try? await executor.execute(GitCommandRequest(directory: root, arguments: arguments, timeout: 20))
    }
}

extension CockpitReleaseDeliveredEntries {
    /// Reads the facts, then retires under the channel's lock only entries still queued with the same commit.
    /// Returns the channel as read afterwards, or nil when nothing was retired.
    /// `bindings` defaults to the board's book on disk (`board-lead-bindings.json`); it runs off the main actor.
    static func retire(
        _ channel: CockpitReleaseQueueWatch.Channel, root: URL, closed: [(String, Int)], now: Date,
        executor: any GitCommandExecuting = GitProcessExecutor(), bindings: BoardLeadReservations? = nil,
    ) async -> CockpitReleaseQueueWatch.Channel? {
        guard let base = await base(root: root, executor: executor) else { return nil }
        let origin = CockpitBoardStart.originURL(ofFolder: root.path)
        let slug = origin.flatMap(CockpitBoardStart.slug(ofRemote:))
        let closedTickets = Set(closed.filter { $0.0 == slug }.map(\.1))
        let book = bindings ?? BoardLeadReservations.decoded(from: try? Data(contentsOf: bindingsFile))
        let facts = await facts(
            channel.state.queue, base: base, root: root, executor: executor, repository: slug,
            mark: slug == nil ? nil : origin.flatMap(mark(ofRepository:)), bindings: book,
        )
        let reasons = reasons(facts, closedTickets: closedTickets)
        guard !reasons.isEmpty, let store = try? ReleaseChannelStore.locate(root) else { return nil }
        let commits = Dictionary(uniqueKeysWithValues: channel.state.queue.map { ($0.id, $0.commit) })
        guard let (state, retired) = try? store.mutate({ state -> (ReleaseChannelState, [ReleaseQueueEntry]) in
            // An entry refreshed meanwhile carries a new commit: its facts no longer hold.
            let current = reasons.filter { id, _ in state.queue.contains { $0.id == id && $0.commit == commits[id] } }
            let retired = ReleaseChannel.retireDelivered(&state, reasons: current, actor: actor, now: now)
            return (state, retired)
        }), !retired.isEmpty else { return nil }
        for entry in retired {
            let reason = reasons[entry.id] ?? ""
            CockpitOrchestrationLog.logger.notice(
                "release queue: \(entry.id, privacy: .public) retired, \(reason, privacy: .public)",
            )
        }
        return .init(key: channel.key, project: channel.project, name: channel.name, state: state, root: root)
    }
}

extension CockpitReleaseDeliveredEntries {
    /// A channel is read again only when its queue or the closed tickets changed, or 30 min passed: each read
    /// starts Git processes per entry, and the watchdog slot runs every minute.
    static let recheckAfter: TimeInterval = 30 * 60
    @MainActor private static var checked: [String: (signature: Int, at: Date)] = [:]

    @MainActor
    static func isDue(_ channel: CockpitReleaseQueueWatch.Channel, closed: [(String, Int)], now: Date) -> Bool {
        var hasher = Hasher()
        for entry in channel.state.queue where entry.status == .queued {
            hasher.combine(entry.id)
            hasher.combine(entry.commit)
        }
        for (repository, number) in closed.sorted(by: { ($0.0, $0.1) < ($1.0, $1.1) }) {
            hasher.combine(repository)
            hasher.combine(number)
        }
        let signature = hasher.finalize()
        if let last = checked[channel.key], last.signature == signature,
           now.timeIntervalSince(last.at) < recheckAfter {
            return false
        }
        checked[channel.key] = (signature, now)
        return true
    }
}
