import Foundation
import GitHubBoardAdapter

/// A separate lab bundle can exercise the real board slot and dashboard against loopback services.
/// The installed app cannot enter this mode, even when launched from a lab shell.
public struct CockpitBoardAcceptance: Sendable {
    private static let boardPortKey = "TERMINAL_COCKPIT_BOARD_ACCEPTANCE_PORT"
    private static let relayPortKey = "TERMINAL_COCKPIT_BOARD_ACCEPTANCE_RELAY_PORT"
    static let simulateRateLimitArgument = "--board-simulate-rate-limit"
    private static let labBundlePrefix = "de.exampleorg.TerminalCockpit.perflab"
    private static let temporaryRoot = URL(filePath: "/tmp", directoryHint: .isDirectory)
        .resolvingSymlinksInPath().path

    let boardURL: String
    let relayURL: URL

    static let active = configuration(
        environment: ProcessInfo.processInfo.environment,
        bundleID: Bundle.main.bundleIdentifier,
        foundationHome: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
    )

    /// The throwaway control token `Scripts/perf-lab/run.sh` writes per start; nil outside the lab (TC#429).
    static let labControlTokenFile = controlTokenFile(
        environment: ProcessInfo.processInfo.environment,
        bundleID: Bundle.main.bundleIdentifier,
        foundationHome: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
    )

    static let simulatedRateLimitResetAt = simulatedRateLimitReset(
        arguments: CommandLine.arguments,
        environment: ProcessInfo.processInfo.environment,
        bundleID: Bundle.main.bundleIdentifier,
        foundationHome: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
        now: Date(),
    )

    /// An invalid explicit lab request must never fall back to the real adapter or relay credentials.
    public static var permitsLaunch: Bool {
        let environment = ProcessInfo.processInfo.environment
        let boardRequested = environment[boardPortKey] != nil || environment[relayPortKey] != nil
        let rateLimitRequested = CommandLine.arguments.contains(simulateRateLimitArgument)
        return (!boardRequested || active != nil) && (!rateLimitRequested || simulatedRateLimitResetAt != nil)
    }

    static func configuration(
        environment: [String: String], bundleID: String?, foundationHome: URL,
    ) -> Self? {
        guard isIsolatedLab(environment: environment, bundleID: bundleID, foundationHome: foundationHome),
              let board = port(environment[boardPortKey]), let relay = port(environment[relayPortKey]),
              board != relay, let relayURL = URL(string: "ws://127.0.0.1:\(relay)/mac")
        else { return nil }
        return Self(boardURL: "http://127.0.0.1:\(board)", relayURL: relayURL)
    }

    /// Launch-argument-only simulated 403 rate-limit reset timestamp, strictly isolated to lab bundles.
    static func simulatedRateLimitReset(
        arguments: [String], environment: [String: String], bundleID: String?, foundationHome: URL,
        now: Date = Date(),
    ) -> Date? {
        guard isIsolatedLab(environment: environment, bundleID: bundleID, foundationHome: foundationHome),
              let index = arguments.firstIndex(of: simulateRateLimitArgument),
              arguments.indices.contains(index + 1),
              let seconds = TimeInterval(arguments[index + 1]),
              seconds.isFinite, (1 ... 900).contains(seconds)
        else { return nil }
        return now.addingTimeInterval(seconds)
    }

    /// The ad-hoc signed lab reaches no keychain, so it reads its control token from its own home. Any other
    /// process, the installed app above all, gets no path here, whatever file or environment it finds.
    static func controlTokenFile(
        environment: [String: String], bundleID: String?, foundationHome: URL,
    ) -> URL? {
        guard isIsolatedLab(environment: environment, bundleID: bundleID, foundationHome: foundationHome)
        else { return nil }
        return foundationHome.appending(path: ".perf-lab/control-token")
    }

    private static func isIsolatedLab(
        environment: [String: String], bundleID: String?, foundationHome: URL,
    ) -> Bool {
        guard let bundleID, bundleID.hasPrefix(labBundlePrefix + "."),
              let home = environment["CFFIXED_USER_HOME"], home.hasPrefix("/"),
              let shellHome = environment["HOME"], LaunchEnvironment.isSameDirectory(shellHome, home),
              LaunchEnvironment.isSameDirectory(foundationHome.path, home),
              foundationHome.resolvingSymlinksInPath().path.hasPrefix(temporaryRoot + "/"),
              isolatedPaths(environment, home: foundationHome)
        else { return false }
        return true
    }

    private static func port(_ value: String?) -> UInt16? {
        guard let value, let port = UInt16(value), port >= 1024 else { return nil }
        return port
    }

    private static func isolatedPaths(_ environment: [String: String], home: URL) -> Bool {
        let support = home.appending(path: "Library/Application Support/Terminal Cockpit")
        let paths = [
            "TERMINAL_COCKPIT_APP_SUPPORT_PATH": support,
            "TERMINAL_COCKPIT_DELEGATION_INBOX": support.appending(path: "Delegations"),
            "TERMINAL_COCKPIT_PTY_HOST_DIR": support.appending(path: "PTYHost"),
        ]
        return paths.allSatisfy { key, expected in
            let resolved = expected.resolvingSymlinksInPath().path
            guard resolved.hasPrefix(home.resolvingSymlinksInPath().path + "/") else { return false }
            return environment[key].map { LaunchEnvironment.isSameDirectory($0, resolved) } ?? true
        }
    }

    struct FixtureCredentials: BoardTokenSource {
        /// The loopback servers only. Never read or adopt a user's Keychain item in this mode.
        static let value = "board-acceptance-loopback-test-fixture"

        func token() async throws -> String {
            Self.value
        }
    }
}

@MainActor
extension CockpitBoardComposition {
    static func configured() -> CockpitBoardComposition {
        let fixture = CockpitBoardAcceptance.active
        let resetAt = CockpitBoardAcceptance.simulatedRateLimitResetAt
        guard fixture != nil || resetAt != nil else { return CockpitBoardComposition() }
        let boardURL = fixture?.boardURL ?? "https://api.github.com"
        return CockpitBoardComposition(
            tokenFile: fixture != nil ? nil : KeychainBoardTokenSource.defaultTokenFile,
            makeAdapter: { configuration in
                GitHubBoardAdapter(
                    configuration: configuration,
                    transport: BoardTransportFactory.live(baseURL: boardURL, simulatedRateLimitResetAt: resetAt),
                    tokenSource: fixture != nil
                        ? CockpitBoardAcceptance.FixtureCredentials()
                        : KeychainBoardTokenSource(),
                )
            },
        )
    }
}
