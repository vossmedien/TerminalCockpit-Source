import CoreDomain
import Darwin
import Foundation

public extension ClaudeTranscript {
    /// Several pollers read the same transcripts every few seconds; an unchanged file (same size and
    /// modification date) is parsed once instead of on every poll. Bounded by the bytes read, least
    /// recently used first: each entry holds the parsed text of up to 2 MB (17.10.2026: 256 entries
    /// held ~300 MB). Eviction scans all entries; fine for the few hundred a budget admits.
    final class ReadCache: @unchecked Sendable {
        struct Key: Hashable {
            let path: String
            let tailBytes: Int
        }

        private struct Entry {
            let size: UInt64
            let modifiedAt: Date?
            let transcript: ClaudeTranscript
            let cost: Int
            var lastUse: UInt64
            /// Where the read's complete lines ended, for a grown file to continue from.
            let checkpoint: Checkpoint?
        }

        static let shared = ReadCache()
        static let maximumTailBytes = 2_000_000
        private let byteBudget: Int
        private let lock = NSLock()
        private var entries: [Key: Entry] = [:]
        private var totalCost = 0
        private var clock: UInt64 = 0

        init(byteBudget: Int = 16_000_000) {
            self.byteBudget = byteBudget
        }

        var storedCost: Int {
            lock.withLock { totalCost }
        }

        func value(for key: Key, size: UInt64, modifiedAt: Date?) -> ClaudeTranscript? {
            lock.withLock {
                guard var entry = entries[key], entry.size == size, entry.modifiedAt == modifiedAt else { return nil }
                clock += 1
                entry.lastUse = clock
                entries[key] = entry
                return entry.transcript
            }
        }

        func store(
            _ transcript: ClaudeTranscript, for key: Key, size: UInt64, modifiedAt: Date?, cost: Int,
            checkpoint: Checkpoint? = nil,
        ) {
            lock.withLock {
                clock += 1
                totalCost -= entries[key]?.cost ?? 0
                entries[key] = Entry(
                    size: size, modifiedAt: modifiedAt, transcript: transcript, cost: cost, lastUse: clock,
                    checkpoint: checkpoint,
                )
                totalCost += cost
                while totalCost > byteBudget, entries.count > 1,
                      let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                    totalCost -= oldest.value.cost
                    entries[oldest.key] = nil
                }
            }
        }

        func checkpoint(for key: Key) -> Checkpoint? {
            lock.withLock { entries[key]?.checkpoint }
        }

        /// Records parsed by continued reads of `path` since the count was last emptied (at 4096 paths),
        /// for tests and diagnostics.
        func continuedLines(path: String) -> Int {
            lock.withLock { continued[path] ?? 0 }
        }

        func noteContinued(lines: Int, path: String) {
            lock.withLock {
                // A diagnostic count: bounded by emptying it, never by scanning the entries.
                if continued.count >= 4096 {
                    continued.removeAll(keepingCapacity: true)
                }
                continued[path, default: 0] += lines
            }
        }

        private var continued: [String: Int] = [:]

        /// The parsed records of the tails read, by line: a grown transcript parses only its new
        /// lines (`AppendedLineMemo`). Bounded tighter than raw text because `[String: Any]` expands
        /// 5–8× on the ObjC/Foundation heap.
        static let lines = AppendedLineMemo<[String: Any]?>(byteBudget: 12_000_000)

        /// One reader per transcript at a time; paths share 64 locks, so two transcripts rarely wait
        /// for each other (ceiling: a per-path lock table would remove that).
        private static let flights = (0 ..< 64).map { _ in NSLock() }

        static func flight(for path: String) -> NSLock {
            flights[Int(UInt(bitPattern: path.hashValue) % UInt(flights.count))]
        }

        /// Visits every line of `data` (read from `start` of `path`) that is a JSON object, in order,
        /// without holding them all: an uncached full-history read keeps no decoded copy. With a path,
        /// complete lines come from and go to `lines`; the unterminated last one never does.
        static func visitRecords(
            in data: Data, path: String?, start: UInt64, _ visit: ([String: Any]) -> Void,
        ) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let newline = memchr(base + offset, 0x0A, raw.count - offset)
                        .map { base.distance(to: UnsafeRawPointer($0)) }
                    let end = newline ?? raw.count
                    defer { offset = end + 1 }
                    guard end > offset else { continue }
                    let line = UnsafeRawBufferPointer(start: base + offset, count: end - offset)
                    let record = if let path, newline != nil {
                        lines.value(path: path, position: start + UInt64(offset), bytes: line, parse: object)
                    } else {
                        object(Data(line))
                    }
                    if let record {
                        visit(record)
                    }
                }
            }
        }

        private static func object(_ line: Data) -> [String: Any]? {
            try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        }
    }
}
