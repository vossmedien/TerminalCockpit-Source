import Darwin
import Foundation

/// Private, bounded runtime metadata. Tokens never enter diagnostics or a session snapshot.
enum CodexPrivateRuntimeFile {
    static func read(_ url: URL, maximumBytes: Int = 8192) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            return nil
        }
        guard fd >= 0 else { throw CodexManagedServerError.privateDirectory }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= maximumBytes else {
            throw CodexManagedServerError.privateDirectory
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw CodexManagedServerError.privateDirectory }
        return data
    }

    static func replace(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CodexManagedServerError.privateDirectory }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer {
            close(fd)
            unlink(temporary.path)
        }
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0, rename(temporary.path, url.path) == 0 else {
            throw CodexManagedServerError.privateDirectory
        }
    }
}

/// Held for the controller's whole attachment. Another app instance cannot adopt the same
/// server until detach/crash releases this descriptor. Never unlink a held lock inode.
final class CodexRuntimeControlLock: Sendable {
    private let descriptor: Int32

    init(directory: URL) throws {
        let url = directory.appendingPathComponent("controller.lock")
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CodexManagedServerError.privateDirectory }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw CodexManagedServerError.unavailable
        }
        descriptor = fd
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
