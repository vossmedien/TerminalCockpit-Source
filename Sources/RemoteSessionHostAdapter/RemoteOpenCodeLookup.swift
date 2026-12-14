import Foundation
import TerminalAPI

/// The app's own `opencode` calls for a tile that runs on the other Mac (delegation 3d7927fd): session
/// list and export, goal and interrupt commands, service stop. They need that Mac's OpenCode
/// database and service, so a shim here runs each one there over `ssh`, in the same folder, with the
/// tile's translated environment (the positive list; nothing else of this Mac goes along). Every
/// caller keeps its code and only receives this configuration instead of the local one.
extension RemoteSessionService {
    static let destinationVariable = "TERMINAL_COCKPIT_REMOTE_DESTINATION"
    static let executableVariable = "TERMINAL_COCKPIT_REMOTE_EXECUTABLE"

    /// Same environment as the tile's process there, but the shim as executable and no host binding.
    /// Nil for a Claude record or one recorded before its CLI path was kept.
    public func lookupConfiguration(
        _ local: TerminalLaunchConfiguration, record: RemoteSessionRecord,
    ) throws -> TerminalLaunchConfiguration? {
        guard record.runtime == .openCode, let executable = record.executable else { return nil }
        let state = RemoteHostState(
            cpuBusy: 0, gameMode: false, sessionCount: 0, claudePath: nil,
            path: record.path ?? "/usr/bin:/bin:/usr/sbin:/sbin", temporaryDirectory: record.temporaryDirectory,
            accountSignedIn: true, opencodePath: executable,
        )
        let target = RemoteLaunchTranslator.Target(
            site: site, state: state, token: record.token, key: record.key, runtime: .openCode,
        )
        var environment = try RemoteLaunchTranslator().translate(local, for: target).configuration.environment
        environment[Self.destinationVariable] = site.destination
        environment[Self.executableVariable] = executable
        return try TerminalLaunchConfiguration(
            executable: installShim(), arguments: local.arguments, workingDirectory: local.workingDirectory,
            environment: environment, inheritsEnvironment: false, scrollbackLines: local.scrollbackLines,
        )
    }

    /// The shim in this site's local folder (0700), rewritten only when its text changed.
    func installShim() throws -> URL {
        try FileManager.default.createDirectory(
            atPath: site.localDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        let url = URL(fileURLWithPath: site.localDirectory + "/opencode-remote")
        if (try? String(contentsOf: url, encoding: .utf8)) != Self.shim {
            try Data(Self.shim.utf8).write(to: url, options: [.atomic])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Exports every variable it was given except its own two and the shell's bookkeeping; single
    /// quotes keep each value one word for the shell there.
    static let shim = #"""
    #!/bin/zsh
    # Terminal Cockpit: runs this opencode call on the Mac that runs the tile (RemoteOpenCodeLookup).
    emulate -L zsh
    destination=${TERMINAL_COCKPIT_REMOTE_DESTINATION:-} executable=${TERMINAL_COCKPIT_REMOTE_EXECUTABLE:-}
    [[ -n $destination && -n $executable ]] || exit 127
    local -a pairs
    local name
    for name in ${(ko)parameters}; do
      [[ ${parameters[$name]} == *export* ]] || continue
      case $name in
        TERMINAL_COCKPIT_REMOTE_*|PWD|OLDPWD|SHLVL|_) continue ;;
      esac
      pairs+=("$name=${(P)name}")
    done
    command="cd ${(qq)PWD} && exec /usr/bin/env -i ${(j: :)${(@qq)pairs}} ${(qq)executable} ${(j: :)${(@qq)@}}"
    exec /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8 -- "$destination" "$command"
    """#
}
