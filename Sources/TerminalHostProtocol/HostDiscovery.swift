import Darwin
import Foundation

/// Read-only discovery distinguishes definite absence from an unreachable retained host.
public enum HostDiscovery {
    /// The caller owns the returned descriptor. This never starts a host or changes its paths.
    public static func connectIfPresent(paths: HostPaths, timeout: TimeInterval = 2) throws -> Int32? {
        do { return try HostSocket.connect(path: paths.socket, timeout: timeout) }
        catch let HostSocketError.system("connect", code) where code == ENOENT || code == ECONNREFUSED {
            try confirmHostIsAbsent(paths)
            return nil
        }
    }

    private static func confirmHostIsAbsent(_ paths: HostPaths) throws {
        let descriptor = Darwin.open(paths.lock, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                return
            }
            throw HostSocketError.system("host lock", errno)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
            throw HostSocketError.system("host lock", EACCES)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw HostSocketError.system("host lock", errno)
        }
        _ = flock(descriptor, LOCK_UN)
    }
}
