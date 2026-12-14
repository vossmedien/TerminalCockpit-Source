import Darwin
import Foundation
import ProjectFeature

/// A separate preference file; neither workspace persistence nor the native instruction journal is touched.
public actor LocalWorkRequestTemplateStore: WorkRequestTemplatePersistence {
    public static let maximumBytes = 1_048_576
    private let configuredDirectory: URL?

    private var directory: URL {
        configuredDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Terminal Cockpit/WorkRequestTemplates", directoryHint: .isDirectory)
    }

    public init(directory: URL? = nil) {
        configuredDirectory = directory
    }

    public func loadTemplates() async throws -> WorkRequestTemplateSnapshot {
        try withLock(LOCK_SH) { try readSnapshot() }
    }

    public func saveTemplates(_ snapshot: WorkRequestTemplateSnapshot, expectedRevision: Int) async throws {
        let snapshot = try snapshot.validated()
        guard expectedRevision >= 0, expectedRevision < Int.max, snapshot.revision == expectedRevision + 1 else {
            throw WorkRequestTemplateError.revisionConflict
        }
        try withLock(LOCK_EX) {
            guard try readSnapshot().revision == expectedRevision else {
                throw WorkRequestTemplateError.revisionConflict
            }
            let bytes = try JSONEncoder().encode(snapshot)
            guard bytes.count <= Self.maximumBytes else { throw WorkRequestTemplateError.invalidStore }
            let destination = directory.appending(path: "templates.json")
            try bytes.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
    }

    private func withLock<T>(_ operation: Int32, perform: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        let lock = Darwin.open(directory.appending(path: "templates.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw WorkRequestTemplateError.unreadableStore }
        defer { Darwin.close(lock) }
        guard flock(lock, operation | LOCK_NB) == 0 else { throw WorkRequestTemplateError.revisionConflict }
        defer { flock(lock, LOCK_UN) }
        return try perform()
    }

    private func readSnapshot() throws -> WorkRequestTemplateSnapshot {
        let path = directory.appending(path: "templates.json").path
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                return .init()
            }
            throw WorkRequestTemplateError.unreadableStore
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= Self.maximumBytes else {
            throw WorkRequestTemplateError.invalidStore
        }
        guard let bytes = try handle.read(upToCount: Self.maximumBytes + 1), bytes.count <= Self.maximumBytes else {
            throw WorkRequestTemplateError.invalidStore
        }
        do { return try JSONDecoder().decode(WorkRequestTemplateSnapshot.self, from: bytes).validated() }
        catch { throw WorkRequestTemplateError.unreadableStore }
    }
}
