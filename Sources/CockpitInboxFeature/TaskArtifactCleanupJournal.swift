import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Cleanup metadata in the existing task inbox. No native task, Session or Goal is created here.
public struct TaskArtifactCleanupJournal: Sendable {
    private let inbox: DelegationInbox
    private static let prefix = "task-artifact-cleanup-"

    public init(inbox: DelegationInbox = .standard) {
        self.inbox = inbox
    }

    @discardableResult
    public func register(_ manifest: TaskArtifactCleanupManifest) throws -> TaskArtifactCleanupReceipt {
        try manifest.validate()
        return try locked {
            if let current = try read(manifest.id) {
                guard current.manifest == manifest else { throw TaskArtifactCleanupError.conflict }
                return current
            }
            let receipt = TaskArtifactCleanupReceipt(
                manifest: manifest, registeredAt: Date().timeIntervalSince1970,
                objects: manifest.artifacts.map { .init(artifactID: $0.id) },
            )
            try write(receipt)
            return receipt
        }
    }

    public func status(_ id: UUID) throws -> TaskArtifactCleanupReceipt {
        guard let receipt = try read(id) else { throw TaskArtifactCleanupError.invalid }
        return receipt
    }

    public func receipts() throws -> [TaskArtifactCleanupReceipt] {
        guard FileManager.default.fileExists(atPath: inbox.directory.path) else { return [] }
        return try InboxListingCache.shared.names(in: inbox.directory).compactMap { name in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(".json"),
                  let id = UUID(uuidString: String(name.dropFirst(Self.prefix.count).dropLast(5))) else { return nil }
            return try InboxReceiptCache.shared.value(at: file(id)) { _ in try read(id) }
        }
    }

    /// An explicit, revision-bound handback only rearms named held objects; unknown never replays.
    @discardableResult
    public func resume(_ id: UUID, artifacts: Set<UUID>, revision: UInt64) throws -> TaskArtifactCleanupReceipt {
        try update(id, revision: revision) { value in
            guard !artifacts.isEmpty, artifacts.isSubset(of: Set(value.objects.map(\.artifactID))) else {
                throw TaskArtifactCleanupError.invalid
            }
            for index in value.objects.indices where artifacts.contains(value.objects[index].artifactID) {
                guard [.held, .failed].contains(value.objects[index].phase)
                else { throw TaskArtifactCleanupError.unknown }
                let previous = TaskArtifactCleanupObjectHistory(value.objects[index])
                value.objects[index].history.append(previous)
                value.objects[index].phase = .pending
                value.objects[index].detail = "Gezielter Handback; ursprüngliche Bindungen werden erneut geprüft."
                value.objects[index].updatedAt = Date()
            }
        }
    }

    @discardableResult
    public func update(
        _ id: UUID, revision: UInt64, _ transform: (inout TaskArtifactCleanupReceipt) throws -> Void,
    ) throws -> TaskArtifactCleanupReceipt {
        try locked {
            var current = try status(id)
            guard current.revision == revision, revision < UInt64.max else { throw TaskArtifactCleanupError.conflict }
            let manifest = current.manifest
            try transform(&current)
            guard current.manifest == manifest,
                  current.objects.map(\.artifactID) == manifest.artifacts.map(\.id) else {
                throw TaskArtifactCleanupError.invalid
            }
            current.revision += 1
            try write(current)
            return current
        }
    }

    private func file(_ id: UUID) -> URL {
        inbox.directory.appending(path: Self.prefix + id.uuidString.lowercased() + ".json")
    }

    private func read(_ id: UUID) throws -> TaskArtifactCleanupReceipt? {
        var metadata = stat()
        let url = file(id)
        if lstat(url.path, &metadata) != 0 {
            guard errno == ENOENT else { throw TaskArtifactCleanupError.busy }
            return nil
        }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw TaskArtifactCleanupError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0,
              (0 ... 65536).contains(metadata.st_size) else { throw TaskArtifactCleanupError.invalid }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(TaskArtifactCleanupReceipt.self, from: handle.readToEnd() ?? Data())
        try receipt.manifest.validate()
        guard receipt.manifest.id == id, receipt.registeredAt.isFinite, receipt.registeredAt > 0,
              receipt.objects.map(\.artifactID) == receipt.manifest.artifacts.map(\.id) else {
            throw TaskArtifactCleanupError.conflict
        }
        return receipt
    }

    private func write(_ value: TaskArtifactCleanupReceipt) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        guard data.count <= 65536 else { throw TaskArtifactCleanupError.invalid }
        let temporary = inbox.directory.appending(path: ".task-cleanup-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw TaskArtifactCleanupError.busy }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data); try handle.synchronize()
        guard rename(temporary.path, file(value.manifest.id).path) == 0 else { throw TaskArtifactCleanupError.busy }
        let directory = open(inbox.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw TaskArtifactCleanupError.busy }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw TaskArtifactCleanupError.busy }
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: inbox.directory, withIntermediateDirectories: true)
        let descriptor = open(
            inbox.directory.appending(path: "task-artifact-cleanup.lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600,
        )
        guard descriptor >= 0 else { throw TaskArtifactCleanupError.busy }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw TaskArtifactCleanupError.busy }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }
}
