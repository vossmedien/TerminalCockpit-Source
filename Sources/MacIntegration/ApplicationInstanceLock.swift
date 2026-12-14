import Darwin
import Foundation

public enum ApplicationInstanceLockError: Error, Equatable, Sendable {
    case alreadyRunning
    case invalidLockFile
    case systemCall(operation: String, code: Int32)
}

private let applicationInstanceLockRegistry = ApplicationInstanceLockRegistry()

public final class ApplicationInstanceLock: @unchecked Sendable {
    private let key: String

    public init(
        fileURL: URL,
        fileManager: FileManager = .default,
    ) throws {
        key = try applicationInstanceLockRegistry.acquire(
            fileURL: fileURL,
            fileManager: fileManager,
        )
    }

    deinit {
        applicationInstanceLockRegistry.release(key: key)
    }
}

private final class ApplicationInstanceLockRegistry: @unchecked Sendable {
    private struct HeldLock {
        let descriptor: Int32
        var ownerCount: Int
    }

    private let stateLock = NSLock()
    private var heldLocks: [String: HeldLock] = [:]

    func acquire(fileURL: URL, fileManager: FileManager) throws -> String {
        let parent = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: parent, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        let canonicalURL = parent.resolvingSymlinksInPath()
            .appending(path: fileURL.lastPathComponent)
            .standardizedFileURL
        let key = canonicalURL.path
        stateLock.lock()
        defer { stateLock.unlock() }
        if var existing = heldLocks[key] {
            existing.ownerCount += 1
            heldLocks[key] = existing
            return key
        }
        let descriptor = canonicalURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(
                path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                mode_t(S_IRUSR | S_IWUSR),
            )
        }
        guard descriptor >= 0 else {
            throw ApplicationInstanceLockError.systemCall(operation: "open", code: errno)
        }
        do {
            try validate(descriptor)
            try setRecordLock(descriptor, type: F_WRLCK)
            heldLocks[key] = HeldLock(descriptor: descriptor, ownerCount: 1)
            return key
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    func release(key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var existing = heldLocks[key] else { return }
        if existing.ownerCount > 1 {
            existing.ownerCount -= 1
            heldLocks[key] = existing
            return
        }
        try? setRecordLock(existing.descriptor, type: F_UNLCK)
        Darwin.close(existing.descriptor)
        heldLocks.removeValue(forKey: key)
    }

    private func validate(_ descriptor: Int32) throws {
        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else {
            throw ApplicationInstanceLockError.systemCall(operation: "fstat", code: errno)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_uid == geteuid()
        else {
            throw ApplicationInstanceLockError.invalidLockFile
        }
        guard Darwin.fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw ApplicationInstanceLockError.systemCall(operation: "fchmod", code: errno)
        }
    }

    private func setRecordLock(_ descriptor: Int32, type: Int32) throws {
        var record = flock()
        record.l_start = 0
        record.l_len = 0
        record.l_pid = 0
        record.l_type = Int16(type)
        record.l_whence = Int16(SEEK_SET)
        guard Darwin.fcntl(descriptor, F_SETLK, &record) == 0 else {
            let code = errno
            if code == EACCES || code == EAGAIN {
                throw ApplicationInstanceLockError.alreadyRunning
            }
            throw ApplicationInstanceLockError.systemCall(operation: "fcntl", code: code)
        }
    }
}
