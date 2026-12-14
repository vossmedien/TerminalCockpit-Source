import Foundation

/// Shared, fail-closed parser for both single-root benchmarks and resource inventories.
package enum ProcessSnapshot {
    static func rows(from output: Data) throws -> [ProcessRow] {
        guard !output.isEmpty, let text = String(data: output, encoding: .utf8) else {
            throw ProcessSampleError.incompleteEvidence
        }
        let lines = text.split(separator: "\n")
        let rows = lines.compactMap(parse)
        guard !lines.isEmpty, rows.count == lines.count else { throw ProcessSampleError.parseLoss }
        try validateSnapshot(rows)
        return rows
    }

    struct ProcessRow: Sendable {
        let pid: Int32
        let parentPID: Int32
        let cpuPercent: Double
        let rssKilobytes: Int
    }

    private static func parse(_ line: Substring) -> ProcessRow? {
        let fields = line.split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 4,
              let pid = Int32(fields[0]),
              let parent = Int32(fields[1]),
              let cpu = Double(fields[2]),
              let rss = Int(fields[3])
        else { return nil }
        guard pid > 0,
              parent >= 0,
              cpu.isFinite,
              cpu >= 0,
              rss >= 0
        else {
            return nil
        }
        return ProcessRow(pid: pid, parentPID: parent, cpuPercent: cpu, rssKilobytes: rss)
    }

    private static func validateSnapshot(_ rows: [ProcessRow]) throws {
        let identifiers = Set(rows.map(\.pid))
        guard identifiers.count == rows.count else {
            throw ProcessSampleError.incompleteEvidence
        }
        let rowsByIdentifier = Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, $0) })
        guard rows.allSatisfy({ $0.parentPID == 0 || identifiers.contains($0.parentPID) }) else {
            throw ProcessSampleError.incompleteEvidence
        }
        var validated: Set<Int32> = []
        for row in rows where !validated.contains(row.pid) {
            var visited: Set<Int32> = []
            var cursor = row
            while !validated.contains(cursor.pid) {
                guard visited.insert(cursor.pid).inserted else {
                    throw ProcessSampleError.incompleteEvidence
                }
                if cursor.parentPID == 0 {
                    break
                }
                guard let parent = rowsByIdentifier[cursor.parentPID] else {
                    throw ProcessSampleError.incompleteEvidence
                }
                cursor = parent
            }
            // Only a chain ending at zero or an already proven chain is reusable.
            validated.formUnion(visited)
        }
    }

    static func descendantPIDs(of root: Int32, rows: [ProcessRow]) -> Set<Int32> {
        scopePIDs(of: [root], childrenByParent: childrenByParent(in: rows)).subtracting([root])
    }

    /// Snapshot-local lookup; no retained process inventory or polling state.
    static func childrenByParent(in rows: [ProcessRow]) -> [Int32: [Int32]] {
        rows.reduce(into: [:]) { $0[$1.parentPID, default: []].append($1.pid) }
    }

    /// Overlapping roots visit each reachable PID once, while retaining detached roots.
    static func scopePIDs(of roots: Set<Int32>, childrenByParent: [Int32: [Int32]]) -> Set<Int32> {
        var result = roots
        var frontier = Array(roots)
        while let parent = frontier.popLast() {
            for child in childrenByParent[parent, default: []] where result.insert(child).inserted {
                frontier.append(child)
            }
        }
        return result
    }

    static func sumRSS(_ rows: [ProcessRow]) throws -> Int {
        try rows.reduce(into: 0) { total, row in
            let result = total.addingReportingOverflow(row.rssKilobytes)
            guard !result.overflow else { throw ProcessSampleError.incompleteEvidence }
            total = result.partialValue
        }
    }

    static func sumCPU(_ rows: [ProcessRow]) throws -> Double {
        try rows.reduce(into: 0) { total, row in
            total += row.cpuPercent
            guard total.isFinite else { throw ProcessSampleError.incompleteEvidence }
        }
    }
}
