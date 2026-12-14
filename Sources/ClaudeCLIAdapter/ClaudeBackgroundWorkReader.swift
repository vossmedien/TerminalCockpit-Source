import Foundation

/// Follows the background work of Claude sessions through their transcripts, off the main thread.
/// A transcript is scanned once from its start, in slices of `budget` bytes per read, for the few
/// records that start or end tasks; later reads take only what was appended. A tail alone lost
/// start records behind a single screenshot line, and a session showed "ready" while its shells ran.
public final class ClaudeBackgroundWorkReader: @unchecked Sendable {
    public static let shared = ClaudeBackgroundWorkReader()

    /// How long an ended task stays listed.
    public static let retention: TimeInterval = 10 * 60
    /// A longer line is a screenshot or a file, never a task record; it is skipped unread.
    static let longestLine = 64 << 20

    private struct Entry {
        let file: ClaudeFileStatus
        var offset: UInt64 = 0
        /// The scan reached the end once; before that the work is unknown.
        var isScanned = false
        var tracker: ClaudeBackgroundTaskTracker
        var files = ClaudeBackgroundFiles()
        /// When it was last read, in reads; the entry read longest ago goes first.
        var used = 0
    }

    /// The conversations one tile showed in one Claude process, the current one last.
    private struct Conversations {
        let processStart: Date
        var transcripts: [URL]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var conversations: [String: Conversations] = [:]
    private var reads = 0
    private let chunkSize: Int
    private let budget: Int
    /// Above the number of transcripts one pass reads: a pass reads every running Claude tile in turn,
    /// so a smaller bound evicted each entry before its next read and every read rescanned its
    /// transcript from the start (1718: ~85 running Claude tiles against 64 entries, the scan the
    /// activity monitor's whole cost). Closed tiles' entries are small and go first. Ceiling: more
    /// than 512 running Claude tiles would thrash again; then evict only entries a pass left unread.
    private let capacity = 512

    public init(chunkSize: Int = 8 << 20, budget: Int = 48 << 20) {
        self.chunkSize = chunkSize
        self.budget = budget
    }

    /// The work of the Claude process started at `processStart`, running or ended within
    /// `retention`. `nil` while the transcript has not been read to its end once; empty without a
    /// transcript or a known process start. `owner` names the tile: after a `/clear` it shows a new
    /// conversation, and the background work of the one before runs on and reports into the new one.
    public func read(
        transcript url: URL, processStart: Date?, now: Date = Date(), owner: String? = nil,
    ) -> [ClaudeBackgroundTask]? {
        lock.withLock {
            let earlier = owner.map { follow($0, to: url, processStart: processStart) } ?? []
            return readLocked(url, processStart: processStart, now: now, earlier: earlier)
        }
    }

    private func readLocked(
        _ url: URL, processStart: Date?, now: Date, earlier: [URL] = [],
    ) -> [ClaudeBackgroundTask]? {
        guard let status = ClaudeFileStatus(url) else {
            entries[url.path] = nil
            return []
        }
        var entry = entries[url.path].flatMap { $0.file.isSameFile(as: status) && $0.offset <= status.size ? $0 : nil }
            ?? Entry(file: status, tracker: .init(sessionDirectory: url.deletingPathExtension()))
        if status.size > entry.offset {
            let reachedEnd = scan(url, into: &entry, size: status.size)
            entry.isScanned = entry.isScanned || reachedEnd
        } else {
            entry.isScanned = true
        }
        defer { store(entry, for: url.path) }
        guard entry.isScanned else { return nil }
        guard let processStart else { return [] }
        for previous in earlier {
            // Unknown until the conversation before is known too.
            guard let carried = readLocked(previous, processStart: processStart, now: now) else { return nil }
            carried.filter(\.isRunning).forEach { entry.tracker.adopt($0) }
        }
        entry.tracker.prune(before: processStart, now: now, retention: Self.retention)
        entry.files.refresh(&entry.tracker, now: now)
        return entry.tracker.current(since: processStart, now: now, retention: Self.retention)
    }

    /// The conversations the owner showed before `url` in the same process, if `url` began in it.
    private func follow(_ owner: String, to url: URL, processStart: Date?) -> [URL] {
        guard let processStart else { return [] }
        var known = conversations[owner].flatMap { $0.processStart == processStart ? $0 : nil }
            ?? Conversations(processStart: processStart, transcripts: [])
        if known.transcripts.last != url {
            known.transcripts = Array((known.transcripts.filter { $0 != url } + [url]).suffix(5))
        }
        if conversations[owner] == nil, conversations.count >= capacity {
            conversations.removeAll()
        }
        conversations[owner] = known
        // A conversation resumed from before the process has its own tasks; `/clear` starts a new one.
        guard let created = ClaudeFileStatus(url)?.createdAt, created >= processStart else { return [] }
        return known.transcripts.dropLast()
    }

    private func store(_ entry: Entry, for path: String) {
        var entry = entry
        reads += 1
        entry.used = reads
        // Transcripts of closed tiles linger otherwise; the one read longest ago goes, never a current one.
        if entries[path] == nil, entries.count >= capacity,
           let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
        }
        entries[path] = entry
    }

    /// Reads from the entry's offset toward `size`, at most `budget` bytes; true once all complete
    /// lines are read and at most a line still being written is left.
    private func scan(_ url: URL, into entry: inout Entry, size: UInt64) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var remaining = budget
        var window = chunkSize
        while entry.offset < size, remaining > 0 {
            let count = Int(min(UInt64(window), size - entry.offset))
            guard (try? handle.seek(toOffset: entry.offset)) != nil,
                  let chunk = try? handle.read(upToCount: count), !chunk.isEmpty
            else { return false }
            let consumed = ClaudeTranscriptPrefilter.visitLines(in: chunk) { entry.tracker.observe($0) }
            if consumed > 0 {
                entry.offset += UInt64(consumed)
                remaining -= consumed
                window = chunkSize
            } else if entry.offset + UInt64(chunk.count) >= size {
                return true
            } else if window < Self.longestLine {
                // One line longer than the window: read it whole next time.
                window *= 2
            } else {
                guard let next = Self.lineEnd(handle, after: entry.offset + UInt64(count), size: size)
                else { return true }
                entry.offset = next
                window = chunkSize
            }
        }
        return entry.offset >= size
    }

    /// The offset just past the next newline at or after `start`; `nil` when the file ends first.
    private static func lineEnd(_ handle: FileHandle, after start: UInt64, size: UInt64) -> UInt64? {
        var position = start
        while position < size {
            guard (try? handle.seek(toOffset: position)) != nil,
                  let chunk = try? handle.read(upToCount: 8 << 20), !chunk.isEmpty
            else { return nil }
            if let newline = chunk.firstIndex(of: 0x0A) {
                return position + UInt64(newline - chunk.startIndex + 1)
            }
            position += UInt64(chunk.count)
        }
        return nil
    }
}
