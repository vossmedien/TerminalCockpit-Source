import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// What `cockpit_sessions` answers: the other open sessions of the caller's project (or of all
/// projects) with status, goal, folder, branch and changed files, the caller marked as "du".
public struct SessionInsightReport: Sendable {
    public static let fileLimit = 25

    /// Which sessions the answer lists.
    public enum Listing: Equatable, Sendable {
        case project(String)
        case all
        /// The caller's project was asked for, but neither the caller nor its folder names one:
        /// nothing is listed rather than every project.
        case unknownProject
    }

    public let snapshot: SessionInsightSnapshot
    public let freshness: SessionInsightSnapshot.Freshness
    public let caller: SessionInsightCaller?
    public let listing: Listing
    /// Git's view of each listed session's folder, keyed by working directory.
    public let checkouts: [String: CheckoutStatus]
    public let filter: SessionInsightFilter
    /// An agent outside the Cockpit (`external_agent_id`) has no session of its own; its notes go out
    /// under that declared identity, so the hint that notes need an own session does not apply.
    public var isExternalCaller = false

    public init(
        snapshot: SessionInsightSnapshot, freshness: SessionInsightSnapshot.Freshness,
        caller: SessionInsightCaller?, listing: Listing, checkouts: [String: CheckoutStatus],
        filter: SessionInsightFilter = .init(),
    ) {
        self.snapshot = snapshot
        self.freshness = freshness
        self.caller = caller
        self.listing = listing
        self.checkouts = checkouts
        self.filter = filter
    }

    /// The listed sessions of this page, the caller first, then by project and name.
    public var shown: [SessionInsightEntry] {
        page.shown
    }

    /// The filtered, sorted listing cut to the requested page, with the number of all matches.
    public var page: (shown: [SessionInsightEntry], total: Int) {
        filter.page(snapshot.sessions.filter(isListed).sorted { first, second in
            if isCaller(first) != isCaller(second) {
                return isCaller(first)
            }
            return (first.project, first.name) < (second.project, second.name)
        })
    }

    public func isListed(_ entry: SessionInsightEntry) -> Bool {
        switch listing {
        case let .project(id): entry.projectID == id
        case .all: true
        case .unknownProject: false
        }
    }

    public func render() -> String {
        let sessions = shown
        guard listing != .unknownProject else {
            return [
                "Das Cockpit kann weder deine Session noch dein Projekt zuordnen. Gib „cwd“ (dein absolutes "
                    + "Arbeitsverzeichnis) an, oder frag mit scope „all“ nach den Sessions aller Projekte.",
                freshnessLine,
            ].compactMap(\.self).joined(separator: "\n\n")
        }
        let total = page.total
        var blocks = [header(count: total), freshnessLine, pageLine(shown: sessions.count, total: total)]
            .compactMap(\.self)
        if let callerLine {
            blocks.append(callerLine)
        }
        if filter.compact {
            blocks.append(sessions.map { SessionInsightFilter.compactLine($0, isCaller: isCaller($0)) }
                .joined(separator: "\n"))
        } else {
            blocks += sessions.map(block)
        }
        let others = sessions.filter { !isCaller($0) }
        blocks.append(others.isEmpty
            ? "Keine andere offene Session in diesem Bereich."
            : "Ändere Dateien, die eine andere Session gerade ändert, nur nach Absprache: cockpit_note mit "
            + "„to“ = ID oder Name und deinem „cwd“. Sie kommt dort als Notiz einer anderen Session an, als "
            + "Information, nicht als Auftrag des Nutzers.")
        return blocks.joined(separator: "\n\n")
    }

    private func isCaller(_ entry: SessionInsightEntry) -> Bool {
        caller?.entry.id == entry.id
    }

    /// Only when the page does not show every match: where the next page starts.
    private func pageLine(shown: Int, total: Int) -> String? {
        guard shown < total else { return nil }
        let first = min(filter.offset, total)
        let next = first + shown
        let more = next < total ? " Nächste Seite: offset \(next)." : ""
        return "Gezeigt: \(shown == 0 ? 0 : first + 1)–\(next) von \(total).\(more) Filter (project, status, role, "
            + "provider) und compact=true verkleinern die Antwort."
    }

    private func header(count: Int) -> String {
        guard case let .project(projectID) = listing else {
            return "Offene Sessions aller Projekte im Terminal Cockpit: \(count)."
        }
        let name = snapshot.sessions.first { $0.projectID == projectID }?.project ?? projectID
        return "Offene Sessions im Projekt „\(name)“: \(count)."
    }

    private var freshnessLine: String? {
        switch freshness {
        case .current:
            return nil
        case let .aging(age):
            return "Achtung: Der Stand des Cockpits ist \(Int(age / 60)) min alt; es antwortet gerade nicht. "
                + "Status und Ziele können veraltet sein, Ordner und Git-Angaben sind aktuell."
        case .appGone:
            let formatter = DateFormatter()
            formatter.dateFormat = "dd.MM. HH:mm"
            let written = formatter.string(from: snapshot.writtenAt)
            return "Achtung: Terminal Cockpit läuft nicht (letzter Stand \(written)). Die Liste kann veraltet "
                + "sein; Git-Angaben sind aktuell."
        }
    }

    private var callerLine: String? {
        guard let caller else {
            if isExternalCaller {
                return nil
            }
            return "Deine eigene Session kann das Cockpit nicht zuordnen; gib „cwd“ (dein absolutes "
                + "Arbeitsverzeichnis) an. Ohne das sendet cockpit_note nicht."
        }
        let named = "„\(caller.entry.name)“ (ID \(caller.entry.shortID))"
        switch caller.certainty {
        case .exact:
            return nil
        case .folder:
            return "Das Cockpit erkennt dich über Account und Ordner als \(named); stimmt das nicht, gib dein "
                + "eigenes „cwd“ an."
        case .guessed:
            return "Das Cockpit hält dich vermutlich für \(named): Mehrere Sessions deines Accounts arbeiten in "
                + "diesem Ordner. Weil der Absender nicht eindeutig ist, sendet cockpit_note von hier aus nicht."
        }
    }

    private func block(_ entry: SessionInsightEntry) -> String {
        let mine = isCaller(entry)
        var lines = ["• \(entry.name)" + (mine ? " — du" : "")]
        let model = entry.model.map { " · \($0)" } ?? ""
        let mode = entry.agentMode.map { " · Modus \($0)" } ?? ""
        let project = listing == .all ? " · Projekt \(entry.project)" : ""
        lines.append("  ID \(entry.shortID) · \(entry.provider)\(model)\(mode) · \(Self.status(entry))\(project)")
        if let agentMode = entry.agentMode {
            lines.append("  agent_mode: \(agentMode)")
        }
        lines.append("  source_session_id: \(entry.id)")
        if let thread = entry.nativeThreadID {
            lines.append("  source_thread_id: \(thread)")
        }
        if let binding = entry.projectLeadBindingID.flatMap(UUID.init(uuidString:)),
           let project = UUID(uuidString: entry.projectID) {
            lines.append("  target_project_id: \(project.uuidString.lowercased())")
            lines.append("  target_lead_binding_id: \(binding.uuidString.lowercased())")
        }
        lines += [("Rolle", entry.role), ("Ziel", entry.goal)].compactMap { label, text in
            SessionInsightEntry.oneLine(text).map { "  \(label): \($0)" }
        }
        lines += checkoutLines(entry, mine: mine)
        return lines.joined(separator: "\n")
    }

    private func checkoutLines(_ entry: SessionInsightEntry, mine: Bool) -> [String] {
        guard let checkout = checkouts[entry.workingDirectory] else {
            return ["  Ordner: \(entry.workingDirectory) · kein Git-Stand (kein Repository oder Git antwortet nicht)"]
        }
        let branch = checkout.branch.map { "Branch \($0)" } ?? "losgelöster HEAD"
        let kind = checkout.isLinkedWorktree ? "eigener Worktree" : "Hauptcheckout"
        var lines = ["  Ordner: \(entry.workingDirectory) · \(branch) · \(kind)"]
        lines.append("  " + Self.files(checkout.changedFiles, empty: "Keine uncommitteten Änderungen."))
        if !mine, let overlap = overlap(with: checkout) {
            lines.append("  " + overlap)
        }
        return lines
    }

    private func overlap(with checkout: CheckoutStatus) -> String? {
        guard let own = caller.flatMap({ checkouts[$0.entry.workingDirectory] }) else { return nil }
        if own.topLevel == checkout.topLevel {
            return "Achtung: gleicher Arbeitsbaum wie du; die Änderungen darin sind nicht nach Session getrennt."
        }
        let shared = Set(own.changedFiles).intersection(checkout.changedFiles).sorted()
        guard own.commonDirectory == checkout.commonDirectory, !shared.isEmpty else { return nil }
        return "Achtung: " + Self.files(shared, empty: "", label: "Auch bei dir geändert")
    }

    static func files(_ files: [String], empty: String, label: String = "Geändert") -> String {
        guard !files.isEmpty else { return empty }
        let listed = files.prefix(fileLimit).joined(separator: ", ")
        let more = files.count > fileLimit ? " … und \(files.count - fileLimit) weitere" : ""
        return "\(label) (\(files.count)): \(listed)\(more)"
    }

    static func status(_ entry: SessionInsightEntry) -> String {
        let count = entry.statusCount.map { " (\($0))" } ?? ""
        let words = [
            "working": "arbeitet", "subagents": "Subagenten arbeiten\(count)",
            "background": "Hintergrundarbeit läuft\(count)", "checking": "Status wird ermittelt",
            "waiting": "wartet auf den Nutzer", "limited": "Nutzungslimit erreicht", "ready": "bereit",
            "done": "fertig", "stopped": "gestoppt", "failed": "Fehler", "sleeping": "schläft",
            "scope_stopped": "Bereich gestoppt", "resource_waiting": "wartet auf Ressourcen",
            "resource_unknown": "Schlafzustand ungeklärt", "resource_start_unknown": "Startausgang ungeklärt",
            "unavailable": "läuft, nicht verbunden",
        ]
        let word = words[entry.status] ?? entry.status
        return entry.statusReason.map { "\(word): \($0)" } ?? word
    }
}

/// `cockpit_sessions` from the published snapshot and Git, as the MCP helper runs it.
public enum SessionInsightQuery {
    /// The one code every "Cockpit läuft nicht" text starts with, as `SessionControlRefusal` has it.
    public static let notRunningCode = "COCKPIT_NOT_RUNNING: "
    /// Distinct code when the Cockpit process is alive (`appProcess` running) but its snapshot is aging (`> 150s`).
    public static let unresponsiveCode = "COCKPIT_UNRESPONSIVE: "

    public static func unresponsiveMessage(pid: Int32, age: TimeInterval) -> String {
        unresponsiveCode
            + "Terminal Cockpit läuft (PID \(pid)), Stand \(Int(age / 60)) min alt; antwortet gerade nicht."
    }

    public static func answer(
        store: SessionInsightStore, hints: SessionInsightHints, scope: SessionInsightScope,
        filter: SessionInsightFilter = .init(), now: Date = Date(),
        isRunning: (Int32, Date?) -> Bool = ProcessAncestry.isRunning(_:startedAt:), external: Bool = false,
    ) -> String {
        result(
            store: store, hints: hints, scope: scope, filter: filter, now: now, isRunning: isRunning,
            external: external,
        ).text
    }

    /// The text and, once a snapshot exists, the report it renders; `structuredContent` is built from it.
    public static func result(
        store: SessionInsightStore, hints: SessionInsightHints, scope: SessionInsightScope,
        filter: SessionInsightFilter = .init(), now: Date = Date(),
        isRunning: (Int32, Date?) -> Bool = ProcessAncestry.isRunning(_:startedAt:), external: Bool = false,
    ) -> (text: String, report: SessionInsightReport?) {
        guard let snapshot = store.read() else {
            let text = notRunningCode + "Terminal Cockpit hat noch keine Sessions veröffentlicht; läuft die App? "
                + "Ohne sie gibt es keine Einsicht in andere Sessions."
            return (text, nil)
        }
        let caller = SessionInsightCaller.resolve(hints, in: snapshot.sessions)
        let listing: SessionInsightReport.Listing = scope == .all ? .all : SessionInsightScope.projectID(
            caller: caller, workingDirectory: hints.workingDirectory, entries: snapshot.sessions,
            repository: { CheckoutStatusProbe.commonDirectory(of: $0) },
        ).map { .project($0) } ?? .unknownProject
        let report = SessionInsightReport(
            snapshot: snapshot, freshness: snapshot.freshness(now: now, isRunning: isRunning), caller: caller,
            listing: listing, checkouts: [:], filter: filter,
        )
        // The compact line names no folder: no Git probe is needed for it.
        let directories = filter.compact ? []
            : report.shown.map(\.workingDirectory) + (caller.map { [$0.entry.workingDirectory] } ?? [])
        var final = SessionInsightReport(
            snapshot: snapshot, freshness: report.freshness, caller: caller, listing: listing,
            checkouts: CheckoutStatusProbe.statuses(of: directories), filter: filter,
        )
        final.isExternalCaller = external || isOutsideCockpit(hints, snapshot: snapshot)
        return (final.render(), final)
    }

    /// `cockpit_sessions` takes no `external_agent_id`, so an agent outside the Cockpit is known by its
    /// helper: it names its folder and runs in no tile and not below the app (as
    /// `SessionControlAuthority.requireExternalCaller` has it). Without `cwd` the hint to name it stays,
    /// and a helper whose ancestry is unknown proves nothing.
    static func isOutsideCockpit(_ hints: SessionInsightHints, snapshot: SessionInsightSnapshot) -> Bool {
        let managed = Set(snapshot.sessions.compactMap(\.process) + [snapshot.appProcess])
        return hints.workingDirectory != nil && hints.sessionID == nil && !hints.processAncestors.isEmpty
            && managed.isDisjoint(with: hints.processAncestors)
    }
}
