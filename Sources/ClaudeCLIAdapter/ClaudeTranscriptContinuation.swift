import Darwin
import Foundation

/// Perf 2015/2016 Rang 3: every activity pass re-read the whole tail of each transcript Claude had
/// written to since, hashed each of its lines for the line memo and folded every record again
/// (`ClaudeTranscript.read/parse` 781 samples, `GoalMarkers.observe` 236 of them). A cached tail read
/// now keeps the fold of its complete lines and where they ended; a grown transcript reads and folds
/// only its appended bytes. The window then reaches back to the first read's start: a continued
/// read covers between `tailBytes` and `continuationSpan` × `tailBytes` of the file (more history,
/// never less), and a file within its tail is folded exactly as a full read would.
extension ClaudeTranscript {
    /// The state of folding records in order; a copy continues where its records ended
    /// (`ClaudeTranscriptContinuation.swift`).
    struct Fold {
        private var messages: [Message] = []
        private var isWorking = false
        private var lastActivity: Date?
        private var goalPaused = false
        private var goal = GoalMarkers()
        private var nativeTurnEvents: [NativeTurnEvent] = []

        mutating func observe(_ record: [String: Any]) {
            guard record["isSidechain"] as? Bool != true else { return }
            let date = (record["timestamp"] as? String).flatMap(ClaudeTranscript.date)
            goal.observe(record, date: date)
            let type = record["type"] as? String
            if type == "user" || type == "assistant" {
                lastActivity = date ?? lastActivity
            }
            if type == "user" {
                goalPaused = false
            }
            ClaudeTranscript.observe(
                record, date: date, messages: &messages, isWorking: &isWorking, goalPaused: &goalPaused,
                nativeTurnEvents: &nativeTurnEvents,
            )
        }

        func transcript(revision: String) -> ClaudeTranscript {
            var transcript = ClaudeTranscript(
                revision: revision, messages: messages, isWorking: isWorking, lastActivity: lastActivity,
            )
            transcript.nativeTurnEvents = nativeTurnEvents
            transcript.isGoalPaused = goalPaused || goal.interrupted
            transcript.apply(goal)
            return transcript
        }
    }

    /// Where a cached tail read's complete lines ended and what they folded to.
    struct Checkpoint {
        let device: Int32
        let inode: UInt64
        /// The first byte the fold covers and the byte after its last complete line.
        let anchor: UInt64
        let end: UInt64
        /// The bytes right before `end`: a file rewritten in place no longer holds them there.
        let seam: Data
        let fold: Fold
    }

    /// One tail read: its transcript and, for a line-memo read, the fold of its complete lines.
    struct TailRead {
        let transcript: ClaudeTranscript
        let start: UInt64
        let data: Data
        let complete: (bytes: Int, fold: Fold)?

        /// Nil without a complete line or when the read file is no longer identifiable.
        func checkpoint(descriptor: Int32) -> Checkpoint? {
            var info = stat()
            guard let complete, complete.bytes > 0, fstat(descriptor, &info) == 0 else { return nil }
            return Checkpoint(
                device: info.st_dev, inode: info.st_ino, anchor: start, end: start + UInt64(complete.bytes),
                seam: data.subdata(in: max(0, complete.bytes - seamBytes) ..< complete.bytes), fold: complete.fold,
            )
        }
    }

    static let continuationSpan: UInt64 = 2
    static let seamBytes = 256

    /// The transcript of a grown file from its cached checkpoint, stored as the key's new entry; nil
    /// when the file is another, was rewritten, outgrew the span or the result holds no turn record
    /// (a full read then decides, widening it if needed).
    static func continuedRead(
        _ url: URL, key: ReadCache.Key, fileSize: UInt64, modifiedAt: Date?, tailBytes: Int,
    ) -> ClaudeTranscript? {
        guard tailBytes > 0, tailBytes <= ReadCache.maximumTailBytes,
              let checkpoint = ReadCache.shared.checkpoint(for: key),
              fileSize > checkpoint.end, fileSize - checkpoint.anchor <= UInt64(tailBytes) * continuationSpan,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var info = stat()
        let seamStart = checkpoint.end - UInt64(checkpoint.seam.count)
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_dev == checkpoint.device,
              info.st_ino == checkpoint.inode, UInt64(max(info.st_size, 0)) == fileSize,
              (try? handle.seek(toOffset: seamStart)) != nil,
              let data = try? handle.read(upToCount: Int(fileSize - seamStart)),
              data.count == Int(fileSize - seamStart), data.prefix(checkpoint.seam.count) == checkpoint.seam
        else { return nil }
        let appended = data.dropFirst(checkpoint.seam.count)
        let complete = appended.lastIndex(of: 0x0A).map { appended.startIndex.distance(to: $0) + 1 } ?? 0
        var fold = checkpoint.fold
        var lines = 0
        ReadCache.visitRecords(in: appended.prefix(complete), path: nil, start: 0) {
            fold.observe($0)
            lines += 1
        }
        var current = fold
        ReadCache.visitRecords(in: appended.dropFirst(complete), path: nil, start: 0) { current.observe($0) }
        var transcript = current.transcript(revision: "\(fileSize)")
        guard !transcript.lacksTurnRecord else { return nil }
        transcript.isTailTruncated = checkpoint.anchor > 0
        transcript.modifiedAt = modifiedAt
        let end = checkpoint.end + UInt64(complete)
        let joined = checkpoint.seam + appended.prefix(complete)
        let next = Checkpoint(
            device: checkpoint.device, inode: checkpoint.inode, anchor: checkpoint.anchor, end: end,
            seam: Data(joined.suffix(seamBytes)), fold: fold,
        )
        ReadCache.shared.store(
            transcript, for: key, size: fileSize, modifiedAt: modifiedAt, cost: Int(fileSize - checkpoint.anchor),
            checkpoint: next,
        )
        ReadCache.shared.noteContinued(lines: lines, path: url.path)
        return transcript
    }
}
