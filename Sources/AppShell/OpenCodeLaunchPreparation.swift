import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import TerminalAPI

extension OpenCodeSessionSupport {
    /// Builds one launch from the account's state: an existing account creates and provisions its
    /// home, a removed account may only use a home that already exists (review 3, D5). A tile on
    /// another Mac gets that Mac's launch and lookups (`CockpitRemoteHost+light-hostOpenCode`).
    static func preparedConfiguration(
        _ mode: OpenCodeLaunchMode, directory: URL, model: String?, tileID: SessionID?,
        environment: [String: String], writesServiceDigest: Bool, home homeOverride: URL?,
        account: AccountID, placesWorker: Bool = false,
    ) throws -> TerminalLaunchConfiguration {
        let home = try preparedHome(for: account, override: homeOverride)
        guard let executable = OpenCodeExecutableLocator.locate(environment: environment) else {
            throw OpenCodeSessionError.executableMissing
        }
        let configHome = configHome(for: account, tile: tileID, home: home)
        let previousDigest = tileID == nil ? nil : OpenCodeAccountProvisioning.configuredDigest(in: configHome)
        var request = launchRequest(
            mode, directory: directory, model: model, tileID: tileID, home: home, configHome: configHome,
            account: account, writesServiceDigest: writesServiceDigest,
        )
        // Every launch of the tile, lookups and stops too, reads the same role state, so a lookup never
        // starts or re-links the tile's service without its role (and never brings `AGENTS.md` back).
        request.role = tileID == nil ? nil : roleInstructions(configHome: configHome)
        let configuration = try OpenCodeLaunchPlanner().makeConfiguration(
            for: request, executable: executable, environment: environment,
        )
        let route = try CockpitRemoteWorkers.routedOpenCode(
            configuration, tileID: tileID, model: model, home: home, configHome: configHome,
            realLaunch: writesServiceDigest, placesWorker: placesWorker,
        )
        restartServiceIfConfigurationChanged(
            configuration, stopping: route.lookup, writesServiceDigest: writesServiceDigest, tileID: tileID,
            previousDigest: previousDigest,
        )
        return writesServiceDigest ? route.launch : route.lookup
    }

    /// A service keeps the inline config of its start. A launch with another model or another
    /// permission set replaces exactly this tile's service, so the new config applies
    /// (review 8, point 5); the same config keeps the running service across an app restart.
    private static func restartServiceIfConfigurationChanged(
        _ configuration: TerminalLaunchConfiguration, stopping service: TerminalLaunchConfiguration,
        writesServiceDigest: Bool, tileID: SessionID?, previousDigest: String?,
    ) {
        guard writesServiceDigest, let tileID, let previousDigest,
              previousDigest != OpenCodeAccountProvisioning.digest(
                  of: configuration.environment["OPENCODE_CONFIG_CONTENT"] ?? "",
              )
        else { return }
        _ = OpenCodeServiceCommand.stop(
            executable: service.executable, environment: service.environment, directory: service.workingDirectory,
        )
        CockpitOrchestrationLog.logger.notice(
            "opencode service of tile \(tileID.rawValue.uuidString, privacy: .public) restarted for a new config",
        )
    }
}

/// A lead's or worker's role file in its tile home (`OpenCodeRoleInstructions.stored`/`store` in the
/// adapter, which owns the file I/O), written at its start and resume (`prepareOpenCodeRole`, detached)
/// and read by every launch of that tile.
extension OpenCodeSessionSupport {
    static func roleDirectory(configHome: URL) -> URL {
        OpenCodeRoleInstructions.directory(configHome: configHome)
    }

    static func roleInstructions(configHome: URL) -> OpenCodeRoleInstructions? {
        OpenCodeRoleInstructions.stored(configHome: configHome)
    }

    static func writeRole(_ role: (text: String, replacesGlobalRules: Bool)?, configHome: URL) throws {
        try OpenCodeRoleInstructions.store(role, configHome: configHome)
    }
}
