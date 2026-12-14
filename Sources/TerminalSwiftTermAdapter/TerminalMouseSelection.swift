import Foundation

/// A selection the CLI made itself from the mouse reports it got (Claude Code with mouse
/// tracking): a drag or a double or triple click, which the CLI answers by copying the text with
/// OSC 52. Only then is it armed. Any other byte sent to the CLI, and any new press, ends it;
/// Claude drops its selection on the same keys and clicks (replay on 2.1.284, 29.09.2026).
struct TerminalMouseSelection {
    struct Armed: Equatable {
        /// What the CLI copied.
        let text: String
        /// Screen rows the pointer covered, counted from 0 at the top.
        let rows: ClosedRange<Int>
    }

    /// How long after the release the copy may come.
    static let copyWindow: TimeInterval = 1.5
    private static let osc52 = Array("\u{1B}]52;".utf8)

    private var pressedRows: ClosedRange<Int>?
    private var released: (rows: ClosedRange<Int>, at: Date)?
    private(set) var armed: Armed?
    /// The start of an OSC 52 that has not ended yet in the output read so far.
    private var pendingCopy: [UInt8] = []

    /// Bytes the terminal sends to the CLI: mouse reports follow the pointer, anything else ends
    /// the selection.
    mutating func noteSent(_ bytes: some Collection<UInt8>, now: Date = Date()) {
        guard let reports = Self.mouseReports(Array(bytes)) else {
            reset()
            return
        }
        for report in reports {
            follow(report, now: now)
        }
    }

    /// Output from the CLI; an OSC 52 copy right after a release arms the selection.
    mutating func noteReceived(_ bytes: ArraySlice<UInt8>, now: Date = Date()) {
        guard !pendingCopy.isEmpty || Self.find(Self.osc52, in: bytes) != nil else { return }
        var data = pendingCopy + Array(bytes)
        pendingCopy = []
        while let start = Self.find(Self.osc52, in: data) {
            let body = data[(start + Self.osc52.count)...]
            guard let end = body.firstIndex(where: { $0 == 0x07 || $0 == 0x1B }) else {
                // Split across reads; a runaway sequence is dropped rather than kept.
                pendingCopy = data.count - start < 1 << 20 ? Array(data[start...]) : []
                return
            }
            copied(Array(body[..<end]), now: now)
            data = Array(data[(end + 1)...])
        }
    }

    mutating func reset() {
        pressedRows = nil
        released = nil
        armed = nil
    }

    private mutating func follow(_ report: MouseReport, now: Date) {
        if report.isRelease {
            let rows = pressedRows.map { min($0.lowerBound, report.row) ... max($0.upperBound, report.row) }
            released = rows.map { ($0, now) }
            pressedRows = nil
        } else if report.isMotion {
            pressedRows = pressedRows.map { min($0.lowerBound, report.row) ... max($0.upperBound, report.row) }
        } else {
            armed = nil
            released = nil
            pressedRows = report.isLeftButton ? report.row ... report.row : nil
        }
    }

    private mutating func copied(_ body: [UInt8], now: Date) {
        guard let released, now.timeIntervalSince(released.at) <= Self.copyWindow,
              let separator = body.firstIndex(of: 0x3B),
              let data = Data(base64Encoded: Data(body[(separator + 1)...])),
              let text = String(data: data, encoding: .utf8), !text.isEmpty
        else { return }
        armed = Armed(text: text, rows: released.rows)
        self.released = nil
    }

    /// Where `needle` starts; only Escapes are tried, so plain output passes quickly.
    private static func find(_ needle: [UInt8], in data: some RandomAccessCollection<UInt8>) -> Int? {
        var index = data.startIndex
        while let escape = data[index...].firstIndex(of: needle[0]) {
            if data[escape...].starts(with: needle) {
                return data.distance(from: data.startIndex, to: escape)
            }
            index = data.index(after: escape)
        }
        return nil
    }
}

/// One SGR mouse report (ESC [ < button ; column ; row M or m).
struct MouseReport: Equatable {
    let button: Int
    let row: Int
    let isRelease: Bool

    var isMotion: Bool {
        button & 32 != 0
    }

    var isLeftButton: Bool {
        button & ~(4 | 8 | 16 | 32) == 0
    }
}

extension TerminalMouseSelection {
    /// The reports in `bytes`, or nil when anything else is in them.
    static func mouseReports(_ bytes: [UInt8]) -> [MouseReport]? {
        var reports: [MouseReport] = []
        var rest = bytes[...]
        while !rest.isEmpty {
            guard rest.starts(with: [0x1B, 0x5B, 0x3C]),
                  let final = rest.firstIndex(where: { $0 == 0x4D || $0 == 0x6D })
            else { return nil }
            let fields = String(bytes: rest[(rest.startIndex + 3) ..< final], encoding: .ascii)?
                .split(separator: ";").compactMap { Int($0) } ?? []
            guard fields.count == 3 else { return nil }
            reports.append(MouseReport(button: fields[0], row: fields[2] - 1, isRelease: rest[final] == 0x6D))
            rest = rest[(final + 1)...]
        }
        return reports.isEmpty ? nil : reports
    }
}
