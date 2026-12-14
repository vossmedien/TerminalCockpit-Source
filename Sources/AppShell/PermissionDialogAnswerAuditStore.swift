import Darwin
import Foundation

/// The file work of a permission answer, off the main actor (`Scripts/check-ui-thread-io.sh`): appending to
/// the answer log and watching the hook's response file. One actor, so log lines never interleave.
actor PermissionDialogAnswerAuditStore {
    static let shared = PermissionDialogAnswerAuditStore()

    /// Appends one line; the folder is created 0700 and the file 0600 at once, never with the umask's mode first.
    func append(_ line: Data, to file: URL) throws {
        try makeDirectory(file.deletingLastPathComponent())
        // A new file gets exactly 0600 whatever the umask; an existing one keeps its mode.
        var descriptor = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if descriptor >= 0 {
            guard fchmod(descriptor, 0o600) == 0 else { throw failure(closing: descriptor) }
        } else if errno == EEXIST {
            descriptor = open(file.path, O_WRONLY | O_APPEND | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: line)
    }

    func exists(_ file: URL) -> Bool {
        access(file.path, F_OK) == 0
    }

    func remove(_ file: URL) {
        unlink(file.path)
    }

    private func makeDirectory(_ directory: URL) throws {
        guard !exists(directory) else { return }
        try makeDirectory(directory.deletingLastPathComponent())
        if mkdir(directory.path, 0o700) == 0 {
            guard chmod(directory.path, 0o700) == 0 else { throw failure() }
        } else if errno != EEXIST {
            throw failure()
        }
    }

    private func failure(closing descriptor: Int32? = nil) -> POSIXError {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        if let descriptor {
            close(descriptor)
        }
        return error
    }
}
