import AutomationDomain
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import os
import RemoteSessionHostAdapter
import TerminalAPI
import TerminalSwiftTermAdapter

/// Claude workers on Inhouse or light-host (ADR 0063; light-host in `CockpitRemoteHost+light-host`). A new worker of
/// an enabled project may start on a site whose setting is on; a tile recorded on a site always
/// reattaches there and never starts a second process on this Mac. Everything else launches as before.
enum CockpitRemoteWorkers {
    nonisolated static let enabledKey = "cockpit.remote.inhouse.workers"
    /// Further folder names and words whose projects never run elsewhere, added to the fixed
    /// `RemoteProjectExclusion.defaultEntries` (customers, ASF/Sixt), which no setting removes; every
    /// other project may (delegation 8a026ada; replaces the former allowlist `cockpit.remote.inhouse.projects`).
    nonisolated static let excludedProjectsKey = "cockpit.remote.excluded-projects"
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "RemoteWorkers")

    /// What a start knows before its tile has a link: the class the worker runs with and whether the
    /// delegator asked for this Mac (`placement: local`). Readable off the main actor, so the site
    /// choice sees it on the launch's own path.
    struct LaunchNote: Equatable, Sendable {
        var taskClass: DelegationTaskClass?
        var requiresLocal: Bool
        var requirements: RemoteTaskRequirements = .none
    }

    final class LaunchNotes: @unchecked Sendable {
        private let lock = NSLock()
        private var notes: [SessionID: LaunchNote] = [:]

        func set(_ note: LaunchNote, for tile: SessionID) {
            lock.withLock { notes[tile] = note }
        }

        func remove(_ tile: SessionID) {
            lock.withLock { notes[tile] = nil }
        }

        func note(_ tile: SessionID) -> LaunchNote? {
            lock.withLock { notes[tile] }
        }
    }

    nonisolated static let launchNotes = LaunchNotes()

    /// Records the delegator's wish for this start; `launchHint` reads it until `forgetLaunch`.
    static func noteLaunch(
        _ tileID: SessionID, taskClass: DelegationTaskClass?, placement: DelegationPlacement?,
        requirements: RemoteTaskRequirements = .none,
    ) {
        launchNotes.set(
            LaunchNote(taskClass: taskClass, requiresLocal: placement == .local, requirements: requirements),
            for: tileID,
        )
    }

    /// The tile's worker process is up (or gave up): later lookups must not reuse the note.
    static func forgetLaunch(_ tileID: SessionID) {
        launchNotes.remove(tileID)
    }

    nonisolated static func launchHint(_ tileID: SessionID) -> LaunchNote? {
        launchNotes.note(tileID)
    }

    /// The tile a new worker runs on, with its start note already recorded (`CockpitWorkerLinks`).
    @MainActor
    static func launchTile(
        _ reserved: SessionID?, taskClass: DelegationTaskClass?, placement: DelegationPlacement?,
        requirements: RemoteTaskRequirements = .none,
    ) -> SessionID {
        let tile = CockpitWorkerLinks.shared.launchTile(reserved, taskClass: taskClass)
        noteLaunch(tile, taskClass: taskClass, placement: placement, requirements: requirements)
        return tile
    }

    static var isEnabled: Bool {
        UserDefaults.cockpit.bool(forKey: enabledKey)
    }

    static var excludedProjects: [String] {
        RemoteProjectExclusion.entries(adding: UserDefaults.cockpit.stringArray(forKey: excludedProjectsKey))
    }

    /// The launch on a site when this tile belongs there, else `local` unchanged. API accounts never
    /// reach here (`ClaudeAPISessionSupport`); `placesWorker` is true only for a new worker start (TC#205).
    static func placed(
        _ local: TerminalLaunchConfiguration, _ claude: ClaudeSessionLaunchRequest, _ tileID: SessionID?, worker: Bool,
        placesWorker: Bool = false,
    ) async throws -> TerminalLaunchConfiguration {
        guard let tileID else { return local }
        _ = CockpitRemoteReturnNotice.installed
        guard let configurationDirectory = claude.configurationDirectory,
              let helper = TerminalHostClient.bundled()?.executable else { return try localOnly(tileID, local) }
        let directory = local.workingDirectory
        let requiresLocal = await resolvedRequiresLocal(tileID)
            || CockpitWorkerPlacements.isPlacedInMainCheckout(directory.path)
        let (taskClass, requirements) = await (
            launchClass(tileID), resolvedRequirements(tileID, workingDirectory: directory),
        )
        let sites = candidateSites(
            light: isLight(taskClass: taskClass, model: claude.model), local: requiresLocal,
            requirements: requirements, workingDirectory: directory,
        )
        let launch = claudeLaunch(
            tileID, claude: claude, configurationDirectory: configurationDirectory, helper: helper,
        )
        let resumes = if case .resume = claude.start {
            true
        } else {
            false
        }
        let request = placementRequest(
            placesWorker: placesWorker, resumes: resumes, sites: sites, worker: worker,
            projectAllowed: projectAllowed(directory), requiresLocal: requiresLocal,
        )
        let prefersLocal = CockpitWorkerPlacements.isMacLeadDirectory(directory.path)
        return try await Task.detached(priority: .userInitiated) {
            if let (service, record) = try RemoteSessionService.recorded(tileID.rawValue) {
                return try service.resume(local, record: record, launch: launch)
            }
            guard RemotePlacementPolicy().candidate(request) == .remote else { return local }
            return firstPlacement(
                local, on: sites, launch: launch, request: request,
                requirements: requirements, prefersLocal: prefersLocal,
            )?.configuration ?? local
        }.value
    }

    /// `value` for a tile that may run on this Mac; a tile recorded on a site never does, whatever
    /// account or launch path it resumes with, because a second process would write its conversation.
    static func localOnly<Value>(_ tileID: SessionID, _ value: Value) throws -> Value {
        guard !isRecorded(tileID) else {
            throw RemoteWorkerError.recordedRemotely
        }
        return value
    }

    /// Before the app reads a recorded tile's transcript, it comes from its site.
    static func refreshMirror(_ tileID: SessionID) async {
        await Task.detached(priority: .userInitiated) {
            (try? RemoteSessionService.recorded(tileID.rawValue))?.service.refreshMirror(tileID.rawValue)
        }.value
    }

    /// Queues one pull of a recorded tile's transcript and returns at once; nothing for a tile on this Mac.
    static func queueMirror(_ tileID: SessionID) {
        (try? RemoteSessionService.recorded(tileID.rawValue))?.service.queueMirror(tileID.rawValue)
    }

    /// Whether the tile runs on another Mac (one small file read).
    static func isRecorded(_ tileID: SessionID) -> Bool {
        RemoteSessionRegistry.standard.record(for: tileID.rawValue) != nil
    }

    /// Every own project may run elsewhere; a customer or excluded one never, judged by the worktree
    /// and by its repository, so a worktree outside the customer folder stays here too. A folder whose
    /// repository cannot be read stays here.
    static func projectAllowed(_ directory: URL, excluded: [String] = excludedProjects) -> Bool {
        guard let repository = try? RemoteCommandRunner(site: .inhouse()).git(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: directory.path,
        ).trimmingCharacters(in: .whitespacesAndNewlines), !repository.isEmpty else { return false }
        return !RemoteProjectExclusion.excludes(paths: [directory.path, repository], entries: excluded)
    }
}

/// A tile on another Mac (ADR 0063) confirms a dialog answer only through its transcript, which comes here by a
/// pull: the maintenance's pull, queued behind every recorded tile's commits, came after `timeout` (TC#256,
/// 8753CFAA: the CLI took option 1 at once, the receipt said `dialog_answer_unconfirmed`). The confirmation
/// queues a pull on the site's queue every `remotePull` (at most one waits per tile, so a site that hangs
/// stretches neither the wait nor holds a thread) and waits up to `remoteTimeout`.
extension DialogAnswerConfirmation {
    static var remoteTimeout: Duration = .seconds(30)
    static var remotePull: Duration = .seconds(2)
    /// Whether the tile runs on another Mac, and the pull of its transcript; tests take both here.
    static var isRemote: @MainActor (SessionID) -> Bool = { CockpitRemoteWorkers.isRecorded($0) }
    static var pullTranscript: @MainActor (SessionID) async -> Void = { CockpitRemoteWorkers.queueMirror($0) }
}

/// One confirmation's wait: its deadline, and the transcript pulls of a remote tile while it runs.
@MainActor
final class TranscriptPulls {
    let deadline: ContinuousClock.Instant
    private let session: SessionID
    private let remote: Bool
    private var next = ContinuousClock.now

    init(_ session: SessionID) {
        self.session = session
        remote = DialogAnswerConfirmation.isRemote(session)
        deadline = ContinuousClock.now.advanced(
            by: remote ? DialogAnswerConfirmation.remoteTimeout : DialogAnswerConfirmation.timeout,
        )
    }

    func pullIfDue() async {
        guard remote, ContinuousClock.now >= next else { return }
        await DialogAnswerConfirmation.pullTranscript(session)
        next = ContinuousClock.now.advanced(by: DialogAnswerConfirmation.remotePull)
    }
}

/// A site without the account's sign-in (delegation 8a026ada): the worker goes on to the next host or
/// stays here, and the user gets an inbox entry per site and account with the exact command, instead
/// of a log line nobody reads: once, again after a day while the site still refuses, and anew after it
/// answered signed in (`RemoteSignInReminder`, markers kept across restarts).
extension CockpitRemoteWorkers {
    nonisolated static let signInRequestsKey = "cockpit.remote.signin-requests"

    /// Called with every site's answer for a launch; blocks nothing.
    nonisolated static func noteSignIn(_ reason: String, site: RemoteHostSite, launch: RemoteSessionService.Launch) {
        let missing = RemotePlacementPolicy.isNotSignedIn(reason)
        guard missing || reason == "remote" else { return }
        let folder = launch.configurationDirectory
        let marker = signInMarker(site: site.name, configurationDirectory: folder)
        let command = RemoteSignIn.command(site: site, configurationDirectory: folder, runtime: launch.runtime)
        let account = accountID(configurationDirectory: folder)
        Task { @MainActor in
            var markers = UserDefaults.cockpit.dictionary(forKey: signInRequestsKey) as? [String: Double] ?? [:]
            let id = RemoteSignInReminder.entry(marker, missing: missing, markers: &markers)
            UserDefaults.cockpit.set(markers, forKey: signInRequestsKey)
            guard let id, !CockpitFinishedWork.completions.contains(where: { $0.id == id }) else { return }
            let alias = account.flatMap { id in
                launch.runtime == .claude
                    ? ClaudeAccountsController.shared.accounts.first { $0.id == id }?.alias
                    : OpenCodeAccountsController.shared.accounts.first { $0.id == id }?.alias
            }
            let event = signInRequest(
                site: site.name, runtime: launch.runtime, alias: alias, account: account, command: command, id: id,
            )
            CockpitFinishedWork.completions.append(event)
            logger.notice("sign-in missing on \(site.name, privacy: .public): inbox \(id, privacy: .public)")
        }
    }

    /// The account's id, the folder only for a folder outside the Cockpit's accounts.
    nonisolated static func signInMarker(site: String, configurationDirectory: String) -> String {
        let account = accountID(configurationDirectory: configurationDirectory)?.rawValue.uuidString.lowercased()
        return "remote-signin|" + site + "|" + (account ?? configurationDirectory)
    }

    /// The account of a Cockpit account folder (`…/Accounts/<id>/ClaudeConfig` or `…/OpenCodeHome`).
    nonisolated static func accountID(configurationDirectory: String) -> AccountID? {
        let parts = configurationDirectory.split(separator: "/")
        guard parts.count >= 2, ["ClaudeConfig", "OpenCodeHome"].contains(parts.last) else { return nil }
        return UUID(uuidString: String(parts[parts.count - 2])).map(AccountID.init(rawValue:))
    }

    nonisolated static func signInRequest(
        site: String, runtime: RemoteRuntime, alias: String?, account: AccountID?, command: String, id: String,
        now: Date = Date(),
    ) -> InboxEvent {
        let name = alias ?? account.map { String($0.rawValue.uuidString.prefix(8)) } ?? "Konto"
        let title = runtime == .claude
            ? String(localized: "Claude-Anmeldung auf \(site) fehlt: \(name)", bundle: .main)
            : String(localized: "OpenCode-Anmeldung auf \(site) fehlt: \(name)", bundle: .main)
        let how = runtime == .claude
            ? String(
                localized: """
                Fragt das Passwort des Schlüsselbunds dort und öffnet die Anmeldung; kein Token verlässt den Mac.
                """,
                bundle: .main,
            )
            : String(localized: "Öffnet die Geräteanmeldung im Konto-Ordner dort; nichts wird kopiert.", bundle: .main)
        return InboxEvent(
            id: id, kind: .failure, status: .failed, title: title,
            body: String(
                localized: """
                Worker dieses Kontos können auf \(site) erst laufen, wenn das Konto dort angemeldet ist. Bis dahin \
                starten sie auf dem nächsten freien Mac oder hier. Einmal im Terminal ausführen. \(how)
                \(command)
                """,
                bundle: .main,
            ),
            source: .init(label: name, accountID: account), createdAt: now,
        )
    }
}

enum RemoteWorkerError: Error, LocalizedError {
    case recordedRemotely

    var errorDescription: String? {
        "Diese Sitzung läuft auf einem anderen Mac und kann dort nur mit einem Abo-Konto fortgesetzt werden."
    }
}
