import Darwin
import Foundation

/// Picks the transcript lines that can matter for background work without parsing the others.
/// Most of a transcript is screenshots and file contents in lines of up to a megabyte; the records
/// that start or end tasks are short, or name them near their start or end.
enum ClaudeTranscriptPrefilter {
    static let needles: [[UInt8]] = [
        "task-notification", "backgroundTaskId", "async_launched", "\"timeoutMs\"", "\"task_id\"",
        "resumedAgentId", "\"forked\"", "task_status", "\"run_in_background\"", "\"name\":\"Monitor\"",
        "Monitor started (task",
        // Bash calls for their label: a timeout or Ctrl+B also moves one without `run_in_background`.
        "\"name\":\"Bash\"",
    ].map { Array($0.utf8) }
    /// Beyond this a line is searched only near its start and end.
    static let longLine = 256 << 10
    static let window = 32 << 10

    /// Calls `visit` with every complete line of `data` that holds a needle, parsed, in order.
    /// Returns the bytes up to and including the last newline; 0 when `data` holds no whole line.
    static func visitLines(in data: Data, _ visit: ([String: Any]) -> Void) -> Int {
        data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress, let end = lastNewline(in: raw) else { return 0 }
            var start = 0
            while start < end {
                let next = memchr(base + start, 0x0A, end - start).map { base.distance(to: UnsafeRawPointer($0)) }
                    ?? end
                if matters(base + start, count: next - start),
                   let record = try? JSONSerialization.jsonObject(
                       with: Data(bytes: base + start, count: next - start),
                   ) as? [String: Any] {
                    visit(record)
                }
                start = next + 1
            }
            return end + 1
        }
    }

    static func matters(_ line: UnsafeRawPointer, count: Int) -> Bool {
        guard count > longLine else { return contains(line, count: count) }
        return contains(line, count: window) || contains(line + (count - window), count: window)
    }

    private static func contains(_ bytes: UnsafeRawPointer, count: Int) -> Bool {
        needles.contains { memmem(bytes, count, $0, $0.count) != nil }
    }

    private static func lastNewline(in raw: UnsafeRawBufferPointer) -> Int? {
        var index = raw.count - 1
        while index >= 0, raw[index] != 0x0A {
            index -= 1
        }
        return index >= 0 ? index : nil
    }
}

/// A file's identity, size and dates from one `stat`, without opening it.
struct ClaudeFileStatus: Equatable {
    let device: Int32
    let inode: UInt64
    let size: UInt64
    let modifiedAt: Date
    let createdAt: Date

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = UInt64(max(info.st_size, 0))
        modifiedAt = Self.date(info.st_mtimespec)
        createdAt = Self.date(info.st_birthtimespec)
    }

    func isSameFile(as other: Self) -> Bool {
        device == other.device && inode == other.inode
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
}
