import ClaudeCLIAdapter
import CoreDomain
import Foundation
import RemoteSessionHostAdapter
import TerminalAPI
import TerminalSwiftTermAdapter

/// OpenCode workers on light-host or Inhouse (delegation 3d7927fd). Every OpenCode launch, the app's own
/// lookups included, passes `OpenCodeSessionSupport.preparedConfiguration`, which asks here:
/// - a tile recorded on a site gets that site's launch, and its lookups run there through a shim,
///   because session list, export, goal and service live in that Mac's OpenCode home;
/// - a new worker of an enabled project tries light-host first when its class is light (mechanical or
///   Haiku), then Inhouse, else stays on this Mac; a `placement: local` worker stays here.
/// The sign-in database never moves: a model that needs a sign-in runs only where the account has
/// signed in itself; OpenCode's free models need none.
extension CockpitRemoteWorkers {
    struct OpenCodeRoute {
        /// What a real launch starts.
        let launch: TerminalLaunchConfiguration
        /// What lookups, goal commands and service stops run.
        let lookup: TerminalLaunchConfiguration
    }

    /// Blocks on `ssh`; called off the main actor. `placesWorker` is true only for a new worker's start.
    static func routedOpenCode(
        _ local: TerminalLaunchConfiguration, tileID: SessionID?, model: String?, home: URL, configHome: URL,
        realLaunch: Bool, placesWorker: Bool,
    ) throws -> OpenCodeRoute {
        let unchanged = OpenCodeRoute(launch: local, lookup: local)
        guard let tileID else { return unchanged }
        _ = CockpitRemoteReturnNotice.installed
        let launch = { (helper: URL) in
            openCodeLaunch(
                tileID, directory: local.workingDirectory, home: home, configHome: configHome, helper: helper,
            )
        }
        // A recorded tile runs only on its own site; nothing of it starts or looks up on this Mac.
        if let (service, record) = try RemoteSessionService.recorded(tileID.rawValue) {
            guard let lookup = try service.lookupConfiguration(local, record: record) else {
                throw RemoteWorkerError.recordedRemotely
            }
            guard realLaunch else { return OpenCodeRoute(launch: lookup, lookup: lookup) }
            guard let helper = TerminalHostClient.bundled()?.executable
            else { throw RemoteWorkerError.recordedRemotely }
            return try OpenCodeRoute(
                launch: service.resume(local, record: record, launch: launch(helper)),
                lookup: lookup,
            )
        }
        let hint = launchHint(tileID)
        let requiresLocal = (hint?.requiresLocal == true)
            || hasPersistedLocalPlacement(tileID)
            || CockpitWorkerPlacements.isPlacedInMainCheckout(local.workingDirectory.path)
        let requirements = mergedRequirements(
            hint?.requirements ?? .none, workingDirectory: local.workingDirectory,
        )
        let sites = candidateSites(
            light: isLight(taskClass: hint?.taskClass, model: model), local: requiresLocal,
            requirements: requirements, workingDirectory: local.workingDirectory,
        )
        let prefersLocal = CockpitWorkerPlacements.isMacLeadDirectory(local.workingDirectory.path)
        guard realLaunch, placesWorker, !sites.isEmpty,
              let helper = TerminalHostClient.bundled()?.executable else { return unchanged }
        return try placeNewOpenCode(
            local, tileID: tileID, model: model, folders: (home, configHome),
            sites: sites, policy: (requiresLocal, requirements, prefersLocal), helper: helper,
        )
    }

    private static func placeNewOpenCode(
        _ local: TerminalLaunchConfiguration, tileID: SessionID, model: String?, folders: (home: URL, configHome: URL),
        sites: [RemoteSessionService],
        policy: (requiresLocal: Bool, requirements: RemoteTaskRequirements, prefersLocal: Bool),
        helper: URL,
    ) throws -> OpenCodeRoute {
        let launch = openCodeLaunch(
            tileID, directory: local.workingDirectory, home: folders.home, configHome: folders.configHome,
            helper: helper,
        )
        let request = placementRequest(
            placesWorker: true, resumes: false, sites: sites, worker: true,
            projectAllowed: projectAllowed(local.workingDirectory), requiresLocal: policy.requiresLocal,
            runtime: .openCode, requiresLogin: !isFreeOpenCodeModel(model),
        )
        guard RemotePlacementPolicy().candidate(request) == .remote,
              let placed = firstPlacement(
                  local, on: sites, launch: launch, request: request,
                  requirements: policy.requirements, prefersLocal: policy.prefersLocal,
              )
        else { return OpenCodeRoute(launch: local, lookup: local) }
        guard let record = placed.service.record(for: tileID.rawValue),
              let lookup = try placed.service.lookupConfiguration(local, record: record)
        else { throw RemoteWorkerError.recordedRemotely }
        return OpenCodeRoute(launch: placed.configuration, lookup: lookup)
    }

    /// OpenCode's free models (`opencode/…-free`, as the live catalog marks them) need no sign-in.
    nonisolated static func isFreeOpenCodeModel(_ model: String?) -> Bool {
        guard let model else { return false }
        return model.hasPrefix("opencode/") && model.hasSuffix("-free")
    }

    /// The tile folder goes there before each start and comes back with its goal file; the account's
    /// configuration goes there too. The account home's `.local/share` (its sign-in) never moves.
    private static func openCodeLaunch(
        _ tileID: SessionID, directory: URL, home: URL, configHome: URL, helper: URL,
    ) -> RemoteSessionService.Launch {
        let tile = configHome.deletingLastPathComponent().path
        return RemoteSessionService.Launch(
            tileID: tileID.rawValue, key: "session-\(tileID.rawValue.uuidString)",
            configurationDirectory: home.path, mirroredFolders: [tile],
            referenceFolders: RemoteSessionService.referenceFolders(above: directory),
            helper: helper, runtime: .openCode,
            pushedFolders: [home.appending(path: ".config/opencode").path, tile],
        )
    }
}

extension CockpitRemoteWorkers {
    nonisolated static func isRecordedRemotely(_ tileID: SessionID) -> Bool {
        RemoteSessionRegistry.standard.record(for: tileID.rawValue) != nil
    }

    nonisolated static func mergedRequirements(
        _ base: RemoteTaskRequirements, workingDirectory: URL?,
    ) -> RemoteTaskRequirements {
        guard let workingDirectory else { return base }
        let inferred = RemoteTaskRequirements.infer(workingDirectory: workingDirectory)
        return RemoteTaskRequirements(
            requiresPush: base.requiresPush || inferred.requiresPush,
            requiresBuildTools: base.requiresBuildTools || inferred.requiresBuildTools,
            requiresAppleBuild: base.requiresAppleBuild || inferred.requiresAppleBuild,
        )
    }

    nonisolated static func light-hostRefusalReason(
        light: Bool, light-host: Bool, requirements: RemoteTaskRequirements,
        sites: [RemoteHostSite] = [.light-host(), .inhouse()],
    ) -> String? {
        guard light, light-host, let site = sites.first(where: { $0.name == RemoteHostSite.light-host().name }) else {
            return nil
        }
        return site.refusalReason(for: requirements)
    }

    nonisolated static func claudeLaunch(
        _ tileID: SessionID, claude: ClaudeSessionLaunchRequest, configurationDirectory: URL, helper: URL,
    ) -> RemoteSessionService.Launch {
        let transcript = ClaudeTranscriptStore.transcriptURL(
            sessionID: claude.start.sessionID, workingDirectory: claude.workingDirectory,
            configurationDirectory: configurationDirectory,
        )
        let folders = [
            transcript.deletingLastPathComponent().path,
            configurationDirectory.appending(path: "tasks/\(claude.start.sessionID.uuidString.lowercased())").path,
        ]
        return RemoteSessionService.Launch(
            tileID: tileID.rawValue, key: "session-\(tileID.rawValue.uuidString)",
            configurationDirectory: configurationDirectory.path, mirroredFolders: folders,
            referenceFolders: RemoteSessionService.referenceFolders(above: claude.workingDirectory), helper: helper,
        )
    }
}
