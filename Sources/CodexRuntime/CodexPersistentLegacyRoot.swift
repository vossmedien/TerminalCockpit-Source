import Darwin
import Foundation

extension CodexPersistentServerStore {
    static func legacyRootIfNeeded(for key: String) throws -> URL? {
        let legacy = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("terminal-cockpit-\(getuid())-\(key)")
        var info = stat()
        // An empty, unlocked legacy directory after orphan stop must not pin the next server.
        if lstat(legacy.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                  info.st_mode & 0o777 == 0o700 else {
                throw CodexManagedServerError.privateDirectory
            }
            let metadata = ["capability", "configuration", "connection.json"].contains { name in
                var file = stat()
                return lstat(legacy.appendingPathComponent(name).path, &file) == 0 || errno != ENOENT
            }
            if try metadata || legacyControllerIsHeld(in: legacy) {
                return legacy.deletingLastPathComponent()
            }
        } else if errno != ENOENT {
            throw CodexManagedServerError.privateDirectory
        }
        return nil
    }

    private static func legacyControllerIsHeld(in directory: URL) throws -> Bool {
        let url = directory.appendingPathComponent("controller.lock")
        let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            return false
        }
        guard fd >= 0 else { throw CodexManagedServerError.privateDirectory }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1 else {
            throw CodexManagedServerError.privateDirectory
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            return true
        }
        flock(fd, LOCK_UN)
        return false
    }
}
