import CryptoKit
import Darwin
import Foundation
import ProjectFeature

/// Retains the latest observation per checkout pair, not an audit trail or Git transaction.
public actor LocalGitWorkspaceReviewReceiptStore: GitWorkspaceReviewReceiptPersistence {
    private static let maximumBytes = 65536
    private let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Terminal Cockpit/GitReviewReceipts", directoryHint: .isDirectory)
    }

    public func latest(source: URL, target: URL) async throws -> GitWorkspaceReviewReceipt? {
        let file = try destination(source: source, target: target)
        return try withLock(file, operation: LOCK_SH) { try read(file, source: source, target: target) }
    }

    public func save(_ receipt: GitWorkspaceReviewReceipt) async throws {
        let receipt = try receipt.validated()
        let file = try destination(source: receipt.source, target: receipt.target)
        try withLock(file, operation: LOCK_EX) {
            // Preserve corrupt or unreadable evidence; do not overwrite it with a fresh claim.
            if let previous = try read(file, source: receipt.source, target: receipt.target),
               previous.observedAt > receipt.observedAt {
                throw GitWorkspaceReviewReceiptError.newerObservation
            }
            let bytes = try JSONEncoder().encode(receipt)
            guard bytes.count <= Self.maximumBytes else { throw GitWorkspaceReviewReceiptError.invalidReceipt }
            try bytes.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    private func destination(source: URL, target: URL) throws -> URL {
        guard source.isFileURL, target.isFileURL else { throw GitWorkspaceReviewReceiptError.invalidReceipt }
        let identity = try JSONEncoder().encode([source.path, target.path])
        let key = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: key + ".json")
    }

    private func withLock<T>(_ file: URL, operation: Int32, perform: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        let lock = Darwin.open(
            file.appendingPathExtension("lock").path,
            O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK,
            0o600,
        )
        guard lock >= 0 else { throw GitWorkspaceReviewReceiptError.unreadableStore }
        defer { Darwin.close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw GitWorkspaceReviewReceiptError.unreadableStore
        }
        guard flock(lock, operation | LOCK_NB) == 0 else { throw GitWorkspaceReviewReceiptError.busyStore }
        defer { flock(lock, LOCK_UN) }
        return try perform()
    }

    private func read(_ file: URL, source: URL, target: URL) throws -> GitWorkspaceReviewReceipt? {
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                return nil
            }
            throw GitWorkspaceReviewReceiptError.unreadableStore
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= Self.maximumBytes,
              let bytes = try handle.read(upToCount: Self.maximumBytes + 1), bytes.count <= Self.maximumBytes
        else { throw GitWorkspaceReviewReceiptError.invalidReceipt }
        do {
            let receipt = try JSONDecoder().decode(GitWorkspaceReviewReceipt.self, from: bytes).validated()
            guard receipt.source == source, receipt.target == target else {
                throw GitWorkspaceReviewReceiptError.invalidReceipt
            }
            return receipt
        } catch { throw GitWorkspaceReviewReceiptError.unreadableStore }
    }
}
