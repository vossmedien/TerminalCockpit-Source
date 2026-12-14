import Foundation
import TerminalHostProtocol

public extension TerminalHostClient {
    /// The host of another Mac behind a forwarded socket in `socketDirectory` (ADR 0063). Tiles show
    /// it through the attach client, the local stand-in that can reconnect after a lost tunnel.
    func remote(socketDirectory: String) -> Self {
        var remote = Self(
            executable: executable, paths: HostPaths(directory: socketDirectory), timeout: 10,
            attachesInBackground: attachesInBackground, launchesHost: false,
        )
        remote.attachQueue = attachQueue
        return remote
    }

    /// The stand-in for a session on another Mac: this helper under the remote process's command
    /// line, so argv and folder checks of the tile hold; key and offset travel in its environment.
    func remoteAttachCommand(key: String, offset: UInt64) -> [String] {
        attachCommand(key: key, offset: offset).environment + [
            "TERMINAL_COCKPIT_ATTACH_KEY=\(key)", "TERMINAL_COCKPIT_ATTACH_OFFSET=\(offset)",
            "TERMINAL_COCKPIT_ATTACH_RECONNECT=1",
        ]
    }
}
