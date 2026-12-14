import CodexAPI
import Darwin
import Foundation

/// Reuses a bounded projection only after checking the same account, thread and file revision.
/// Native thread status and live pending requests are still read on every observation.
actor NativeQuestionRolloutCache {
    typealias Reader = @Sendable (URL, URL, String) throws -> NativeQuestionRollout.Capture?

    private struct Key: Hashable {
        let file: URL
        let sessions: URL
        let threadID: String

        init?(file: URL, sessions: URL, threadID: String) {
            self.file = file.standardizedFileURL.resolvingSymlinksInPath()
            self.sessions = sessions.standardizedFileURL.resolvingSymlinksInPath()
            self.threadID = threadID
            guard self.file.path.hasPrefix(self.sessions.path + "/"),
                  self.file.pathExtension == "jsonl" else { return nil }
        }
    }

    private struct Revision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ file: URL) throws {
            var status = stat()
            guard file.path.withCString({ lstat($0, &status) }) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard status.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
            device = status.st_dev
            inode = status.st_ino
            size = status.st_size
            modifiedSeconds = status.st_mtimespec.tv_sec
            modifiedNanoseconds = status.st_mtimespec.tv_nsec
            changedSeconds = status.st_ctimespec.tv_sec
            changedNanoseconds = status.st_ctimespec.tv_nsec
        }
    }

    private struct Entry {
        let revision: Revision
        let snapshot: CodexNativeWaitingSnapshot
        var lastAccess: UInt64
    }

    private let maximumEntries: Int
    private let reader: Reader
    private var entries: [Key: Entry] = [:]
    private var access: UInt64 = 0

    init(maximumEntries: Int = 128, reader: @escaping Reader = NativeQuestionRollout.capture) {
        precondition(maximumEntries > 0)
        self.maximumEntries = maximumEntries
        self.reader = reader
    }

    func read(file: URL, sessions: URL, threadID: String, now: Date? = nil) throws -> CodexNativeWaitingSnapshot? {
        guard let key = Key(file: file, sessions: sessions, threadID: threadID) else { return nil }
        var retained = false
        defer {
            if !retained {
                entries[key] = nil
            }
        }
        let before = try Revision(key.file)
        access &+= 1
        let capture: NativeQuestionRollout.Capture? = if let entry = entries[key], entry.revision == before {
            .init(snapshot: entry.snapshot, hasCompleteTail: true)
        } else {
            try reader(key.file, key.sessions, threadID)
        }
        guard let capture, try before == Revision(key.file),
              Key(file: file, sessions: sessions, threadID: threadID) == key else { return nil }
        if capture.hasCompleteTail {
            store(.init(revision: before, snapshot: capture.snapshot, lastAccess: access), for: key)
            retained = true
        }
        let snapshot = capture.snapshot
        return .init(
            threadID: snapshot.threadID, pending: snapshot.pending,
            resolvedOccurrenceIDs: snapshot.resolvedOccurrenceIDs, capturedAt: now ?? Date(),
            pendingAsyncQuestions: snapshot.pendingAsyncQuestions,
            resolvedAsyncOccurrenceIDs: snapshot.resolvedAsyncOccurrenceIDs,
            observedAsyncQuestions: snapshot.observedAsyncQuestions,
            recentUserInputs: snapshot.recentUserInputs, activeTurnID: snapshot.activeTurnID,
            endedTurnID: capture.hasCompleteTail ? snapshot.endedTurnID : nil,
            previousEndedTurnID: capture.hasCompleteTail ? snapshot.previousEndedTurnID : nil,
            hasTurnActivityEvidence: snapshot.hasTurnActivityEvidence,
        )
    }

    private func store(_ entry: Entry, for key: Key) {
        if entries[key] == nil, entries.count >= maximumEntries,
           let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            entries[oldest] = nil
        }
        entries[key] = entry
    }
}
