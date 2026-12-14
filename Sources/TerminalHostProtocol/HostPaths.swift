import Darwin
import Foundation

/// Where the host keeps its socket and lock. The socket path must fit `sockaddr_un` (104 bytes),
/// so it lives in a short per-user folder instead of Application Support when that is too long.
public struct HostPaths: Equatable, Sendable {
    public let directory: String

    public init(directory: String) {
        self.directory = directory
    }

    public static var standard: Self {
        let home = NSHomeDirectory()
        let preferred = home + "/Library/Application Support/Terminal Cockpit/PTYHost"
        if (preferred + "/host.sock").utf8.count < 100 {
            return Self(directory: preferred)
        }
        return Self(directory: "/tmp/terminal-cockpit-pty-\(getuid())")
    }

    public var socket: String {
        directory + "/host.sock"
    }

    public var lock: String {
        directory + "/host.lock"
    }

    /// Creates the folder with owner-only access and rejects one owned by someone else.
    public func prepare() throws {
        mkdir(directory, 0o700)
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw HostSocketError.system("directory", EACCES)
        }
        chmod(directory, 0o700)
    }
}

/// Terminal ioctls whose macros Swift does not import.
public enum TerminalControl {
    static let setControllingTerminal: UInt = 0x2000_7461
    static let setWindowSize: UInt = 0x8008_7467
    static let getWindowSize: UInt = 0x4008_7468

    public static func makeControllingTerminal(_ descriptor: Int32) -> Bool {
        ioctl(descriptor, setControllingTerminal, 0) == 0
    }

    public static func setSize(_ descriptor: Int32, columns: Int, rows: Int) {
        var size = winsize(
            ws_row: UInt16(clamping: max(1, rows)), ws_col: UInt16(clamping: max(1, columns)),
            ws_xpixel: 0, ws_ypixel: 0,
        )
        _ = ioctl(descriptor, setWindowSize, &size)
    }

    public static func size(_ descriptor: Int32) -> (columns: Int, rows: Int)? {
        var size = winsize()
        guard ioctl(descriptor, getWindowSize, &size) == 0, size.ws_col > 0, size.ws_row > 0 else { return nil }
        return (Int(size.ws_col), Int(size.ws_row))
    }
}
