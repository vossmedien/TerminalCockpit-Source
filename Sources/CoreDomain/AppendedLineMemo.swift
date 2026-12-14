import Foundation

/// What a growing JSONL file's complete lines parsed to, so a re-read parses only the lines it has
/// not seen. Transcripts and rollouts grow while a session works, and every poll re-parsed their
/// whole tail (1–4 MB) although only the newest lines were new (19.10.2026, build 1612: the parsers
/// held most of 8 worker threads). A line is identified by its file, position, length and a hash of
/// its bytes, so a rewritten file can never return another line's value. Each file keeps only the
/// lines its recent reads covered; files are dropped least recently used beyond `byteBudget` (the
/// summed lengths of the lines held). Eviction scans all files and a prune all lines of one file;
/// fine for the few dozen files and thousands of lines polled.
public final class AppendedLineMemo<Value>: @unchecked Sendable {
    private struct Line {
        let length: Int
        let hash: Int
        let value: Value
    }

    private struct File {
        var lines: [UInt64: Line] = [:]
        var cost = 0
        var lastUse: UInt64 = 0
        var previousStart: UInt64?
        var parsed = 0
    }

    private let byteBudget: Int
    private let lock = NSLock()
    private var files: [String: File] = [:]
    private var totalCost = 0
    private var clock: UInt64 = 0

    public init(byteBudget: Int) {
        self.byteBudget = byteBudget
    }

    /// Lines of `path` parsed rather than served from the memo while it is held, for tests.
    public func parsed(path: String) -> Int {
        lock.withLock { files[path]?.parsed ?? 0 }
    }

    public var storedCost: Int {
        lock.withLock { totalCost }
    }

    /// The value of the complete line `bytes` that starts at `position` in `path`; `parse` runs
    /// outside the lock on a miss.
    public func value(
        path: String, position: UInt64, bytes: UnsafeRawBufferPointer, parse: (Data) throws -> Value,
    ) rethrows -> Value {
        var hasher = Hasher()
        hasher.combine(bytes: bytes)
        let hash = hasher.finalize()
        if let line = lock.withLock({ files[path]?.lines[position] }), line.length == bytes.count, line.hash == hash {
            return line.value
        }
        let value = try parse(Data(bytes))
        lock.withLock {
            files[path, default: File()].parsed += 1
            let old = files[path]?.lines.updateValue(
                .init(length: bytes.count, hash: hash, value: value), forKey: position,
            )
            let added = bytes.count - (old?.length ?? 0)
            files[path]?.cost += added
            totalCost += added
        }
        return value
    }

    /// Ends one read of `path` that began at `start`: keeps the lines from the older start of this
    /// and the previous read (a wider read that alternates with the usual tail stays memoised),
    /// then drops the least recently read files, this one last, while over budget.
    public func finishRead(path: String, start: UInt64) {
        lock.withLock {
            clock += 1
            guard var file = files.removeValue(forKey: path) else { return }
            let floor = min(start, file.previousStart ?? start)
            file.previousStart = start
            file.lastUse = clock
            for (position, line) in file.lines where position < floor {
                file.lines[position] = nil
                file.cost -= line.length
                totalCost -= line.length
            }
            files[path] = file
            // The file just read goes last, but goes too: one long rollout paged backwards must not
            // hold more than the budget either.
            while totalCost > byteBudget,
                  let oldest = files.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                totalCost -= oldest.value.cost
                files[oldest.key] = nil
            }
        }
    }
}
