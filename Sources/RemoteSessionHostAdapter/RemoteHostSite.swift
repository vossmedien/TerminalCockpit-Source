import Foundation
import TerminalAPI

/// One other Mac that runs session processes for this app (ADR 0063). Both Macs use the same uid and
/// the same home path (on light-host a link to its own user's home), so a path written on this Mac names
/// the same place there; that is what keeps worktree, transcript and configuration paths identical.
public struct RemoteHostSite: Equatable, Sendable {
    /// Short name for the tile and logs.
    public let name: String
    /// The `ssh` destination, resolved through the user's own SSH configuration.
    public let destination: String
    /// This Mac's folder for the forwarded sockets of this site (0700).
    public let localDirectory: String
    /// The other Mac's folder of the remote host: helper binaries, host socket, relay socket.
    public let remoteDirectory: String
    /// Bare repositories the remote worktrees belong to.
    public let repositoryDirectory: String
    public let launchAgentLabel: String
    /// The login name there; it may differ from this Mac's while uid and home path are the same.
    public let remoteUser: String
    /// Sessions this site takes at most; it also serves its own user.
    public let maximumSessions: Int
    /// The bundled helper this site runs (`Contents/Helpers`): a Mac below macOS 26 needs the
    /// macOS 15 build (`Scripts/build-legacy-pty-host.sh`).
    public let helperName: String
    /// The other Mac is the build host itself: `inhouse-run` and `build-run` run their step in place there.
    public let runsBuildsItself: Bool
    /// Whether this site has full Xcode / Apple / Swift build capability (Inhouse only, never light-host).
    public let supportsAppleBuilds: Bool
    /// Whether this site has a pushable Git remote (`origin`) and credentials for GitHub pushes (TC#205).
    /// `RemoteWorkspaceSync` keeps the GitHub remote and tokens on this Mac, so false until provisioned.
    public let hasPushableRemote: Bool

    public init(
        name: String, destination: String, localDirectory: String, remoteDirectory: String,
        repositoryDirectory: String, launchAgentLabel: String, remoteUser: String = NSUserName(),
        maximumSessions: Int = 12, helperName: String = "TerminalCockpitPTYHost",
        runsBuildsItself: Bool = false, supportsAppleBuilds: Bool? = nil, hasPushableRemote: Bool = false,
    ) {
        self.name = name
        self.destination = destination
        self.localDirectory = localDirectory
        self.remoteDirectory = remoteDirectory
        self.repositoryDirectory = repositoryDirectory
        self.launchAgentLabel = launchAgentLabel
        self.remoteUser = remoteUser
        self.maximumSessions = maximumSessions
        self.helperName = helperName
        self.runsBuildsItself = runsBuildsItself
        self.supportsAppleBuilds = supportsAppleBuilds ?? runsBuildsItself
        self.hasPushableRemote = hasPushableRemote
    }

    /// Reason this site rejects `requirements`, or `nil` when supported (`#205`, `#266`).
    public func refusalReason(for requirements: RemoteTaskRequirements) -> String? {
        if requirements.requiresAppleBuild, !supportsAppleBuilds {
            return "Xcode / class apple nur auf Inhouse"
        }
        if requirements.requiresBuildTools, !runsBuildsItself {
            return "Build-Werkzeuge nur auf Inhouse"
        }
        if requirements.requiresPush, !hasPushableRemote {
            return "kein pushbares Remote"
        }
        return nil
    }

    /// Whether this site provides every capability the task requires (TC#205, #266).
    public func supports(_ requirements: RemoteTaskRequirements) -> Bool {
        refusalReason(for: requirements) == nil
    }

    /// Inhouse: the build and agent Mac on the local network.
    public static func inhouse(home: String = NSHomeDirectory()) -> Self {
        let support = home + "/Library/Application Support"
        return Self(
            name: "Inhouse", destination: "build-host.local",
            localDirectory: support + "/Terminal Cockpit/Remote/Inhouse",
            remoteDirectory: support + "/Terminal Cockpit Remote",
            repositoryDirectory: home + "/inhouse/agents/repos",
            launchAgentLabel: "de.exampleorg.terminalcockpit.remotehost", runsBuildsItself: true,
        )
    }

    /// light-host: the user's Intel MacBook for light workers (no Xcode, Computer Use or Chromium there).
    /// Its user is `christianvoss`; `light-host-remote-host-setup` links this Mac's home path to that
    /// user's home and adds the data volume, so every path stays the same (delegation 3d7927fd).
    public static func light-host(home: String = NSHomeDirectory()) -> Self {
        let support = home + "/Library/Application Support"
        return Self(
            name: "light-host", destination: "light-host",
            localDirectory: support + "/Terminal Cockpit/Remote/light-host",
            remoteDirectory: support + "/Terminal Cockpit Remote",
            repositoryDirectory: home + "/inhouse/agents/repos",
            launchAgentLabel: "de.exampleorg.terminalcockpit.remotehost",
            remoteUser: "christianvoss", maximumSessions: 6,
            // An Intel MacBookPro15,1 ends at macOS 15.
            helperName: "TerminalCockpitPTYHost-macOS15",
        )
    }

    /// Forwarded end of the other Mac's host socket on this Mac.
    public var localHostSocket: String {
        localDirectory + "/host.sock"
    }

    /// This Mac's relay socket; the reverse tunnel's other end is `remoteRelaySocket`.
    public var localRelaySocket: String {
        localDirectory + "/relay.sock"
    }

    public var remoteHostDirectory: String {
        remoteDirectory + "/PTYHost"
    }

    public var remoteHostSocket: String {
        remoteHostDirectory + "/host.sock"
    }

    public var remoteRelaySocket: String {
        remoteDirectory + "/relay.sock"
    }

    /// The helper every remote session calls for its relayed commands. Its path never changes, so
    /// a relaunch writes the same command line; a newer helper replaces the file atomically.
    public var remoteRelayExecutable: String {
        remoteDirectory + "/bin/current/TerminalCockpitPTYHost"
    }

    public var terminalHost: TerminalRemoteHost {
        TerminalRemoteHost(name: name, socketDirectory: localDirectory)
    }
}
