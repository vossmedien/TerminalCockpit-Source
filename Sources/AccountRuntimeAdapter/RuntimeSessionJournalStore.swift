import CoreDomain
import Darwin
import Foundation
import SessionFeature

/// Append-only native observations. File locking also fences other app windows/processes.
public actor RuntimeSessionJournalStore: RuntimeJournalStoring {
    public static let shared = RuntimeSessionJournalStore(files: .standard)
    let files: RuntimeSwitchPrivateFiles
    private var cached: [SessionID: Cached] = [:]

    private struct Cached {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let snapshot: RuntimeJournalSnapshot
    }

    init(files: RuntimeSwitchPrivateFiles) {
        self.files = files
    }

    public func snapshot(for sessionID: SessionID) throws -> RuntimeJournalSnapshot {
        try files.locked(session: sessionID.rawValue) { directory in
            let fd = try files.openPrivate(directory.appending(path: "journal.jsonl"), flags: O_RDWR | O_CREAT)
            defer { close(fd) }
            return try read(fd, sessionID: sessionID)
        }
    }

    public func append(_ observation: RuntimeJournalObservation) throws -> RuntimeJournalSnapshot {
        let id = observation.segment.sessionID
        return try files.locked(session: id.rawValue) { directory in
            let fd = try files.openPrivate(directory.appending(path: "journal.jsonl"), flags: O_RDWR | O_CREAT)
            defer { close(fd) }
            var snapshot = try read(fd, sessionID: id)
            let additions = try snapshot.additions(for: observation)
            guard !additions.isEmpty else { return snapshot }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var bytes = Data()
            for record in additions {
                try bytes.append(encoder.encode(record))
                bytes.append(0x0A)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try files.synchronize(directory)
            for record in additions {
                try snapshot.apply(record)
            }
            try remember(snapshot, fd: fd)
            return snapshot
        }
    }

    /// Full snapshots retain visible text in memory; very large journals can upgrade to a streaming
    /// index without changing the append-only format. Native tool payloads are never cached here.
    private func read(_ fd: Int32, sessionID: SessionID) throws -> RuntimeJournalSnapshot {
        let metadata = try metadata(fd)
        if let cache = cached[sessionID], cache.inode == metadata.st_ino, cache.size == metadata.st_size,
           cache.modifiedSeconds == metadata.st_mtimespec.tv_sec,
           cache.modifiedNanoseconds == metadata.st_mtimespec.tv_nsec {
            return cache.snapshot
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.seek(toOffset: 0)
        let bytes = try handle.readToEnd() ?? Data()
        let boundary = bytes.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        // A crash can leave only the final line partial. Its cursor was not committed: replay the
        // native source. Corruption in any complete line fails closed and is never truncated away.
        var snapshot = try RuntimeJournalSnapshot(sessionID: sessionID)
        for line in bytes.prefix(boundary).split(separator: 0x0A, omittingEmptySubsequences: false).dropLast() {
            let record: RuntimeJournalRecord
            do { record = try JSONDecoder().decode(RuntimeJournalRecord.self, from: Data(line)) }
            catch { throw RuntimeJournalError.invalidLog }
            try snapshot.apply(record)
        }
        if boundary != bytes.count {
            try handle.truncate(atOffset: UInt64(boundary))
            try handle.synchronize()
        }
        try remember(snapshot, fd: fd)
        return snapshot
    }

    private func remember(_ snapshot: RuntimeJournalSnapshot, fd: Int32) throws {
        let metadata = try metadata(fd)
        cached[snapshot.sessionID] = .init(
            inode: metadata.st_ino, size: metadata.st_size,
            modifiedSeconds: metadata.st_mtimespec.tv_sec, modifiedNanoseconds: metadata.st_mtimespec.tv_nsec,
            snapshot: snapshot,
        )
    }

    private func metadata(_ fd: Int32) throws -> stat {
        var result = stat()
        guard fstat(fd, &result) == 0 else { throw RuntimeJournalError.unavailable }
        return result
    }
}
