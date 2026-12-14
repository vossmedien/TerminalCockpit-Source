import CoreDomain
import Darwin
import Foundation
import SessionFeature

public enum RuntimeSessionFiles {
    /// Claude Code rule that lets a tile read its own handoff package and journal, nothing else outside
    /// its working directory, also under a lead's `dontAsk` (ADR 0025, 27.10.2026). `//` = absolute path.
    public static func claudeReadRule(for session: SessionID) -> String {
        let directory = RuntimeSwitchPrivateFiles.standard.root
            .appending(path: session.rawValue.uuidString.lowercased(), directoryHint: .isDirectory)
        return "Read(/\(directory.path)/**)"
    }
}

/// Only task-owned private files live below this directory; no CLI homes or credentials are copied.
struct RuntimeSwitchPrivateFiles: Sendable {
    let root: URL

    static let standard = Self(root: FileManager.default.homeDirectoryForCurrentUser.appending(
        path: "Library/Application Support/Terminal Cockpit/RuntimeSessions", directoryHint: .isDirectory,
    ))

    func directory(for id: UUID) throws -> URL {
        _ = try validatedRoot()
        let directory = root.appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory)
        try requireDirectory(directory)
        return directory
    }

    func validatedRoot() throws -> URL {
        try requireDirectory(root)
        return root
    }

    func locked<T>(session: UUID, _ operation: (URL) throws -> T) throws -> T {
        let directory = try directory(for: session)
        let fd = try openPrivate(directory.appending(path: "session.lock"), flags: O_RDWR | O_CREAT)
        defer { close(fd) }
        // Journal capture, package writer and switch store share this lock for short file writes; a
        // collision waits briefly instead of failing a phase save (which would roll back the switch).
        // Bounded so a stuck holder surfaces as unavailable rather than hanging the caller's actor.
        var attempts = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            attempts += 1
            guard errno == EWOULDBLOCK, attempts < 200 else { throw RuntimeJournalError.unavailable }
            usleep(10000)
        }
        defer { flock(fd, LOCK_UN) }
        return try operation(directory)
    }

    func openPrivate(_ file: URL, flags: Int32) throws -> Int32 {
        let fd = open(file.path, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RuntimeJournalError.unavailable }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              metadata.st_mode & 0o077 == 0 else {
            close(fd)
            throw RuntimeJournalError.unavailable
        }
        return fd
    }

    /// The caller holds the session lock. Rename and the directory entry are durable before return.
    func write(_ data: Data, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        let temporary = directory.appending(path: ".write-\(UUID().uuidString.lowercased())")
        let fd = try openPrivate(temporary, flags: O_CREAT | O_EXCL | O_WRONLY)
        defer { close(fd); unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(temporary.path, file.path) == 0 else { throw RuntimeJournalError.unavailable }
        try synchronize(directory)
    }

    func synchronize(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RuntimeJournalError.unavailable }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw RuntimeJournalError.unavailable }
    }

    private func requireDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
            )
        } catch { throw RuntimeJournalError.unavailable }
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_mode & 0o077 == 0
        else { throw RuntimeJournalError.unavailable }
    }
}
