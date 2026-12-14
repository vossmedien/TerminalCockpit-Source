import Foundation

package enum ProcessResourceProjection {
    struct RootBindings {
        var scope: Set<Int32> = []
        var ownerIDs: [Int32: Set<String>] = [:]
        var issues: [ProcessResourceIssue] = []
    }

    static func inventory(
        roots: [ProcessResourceRoot], owners: [ProcessResourceOwner],
        rows: [ProcessSnapshot.ProcessRow], before: [Int32: ProcessStartIdentity],
        after: [Int32: ProcessStartIdentity], capturedAt: Date, logicalProcessorCount: Int,
        footprints: [Int32: UInt64] = [:],
    ) throws -> ProcessResourceInventory {
        try validate(roots: roots, owners: owners, logicalProcessorCount: logicalProcessorCount)
        let byPID = Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, $0) })
        var bindings = bind(roots: roots, rows: rows, before: before, after: after)
        let processes = rows.filter { bindings.scope.contains($0.pid) }.map { row in
            usage(row, rows: byPID, bindings: &bindings, before: before, after: after, footprint: footprints[row.pid])
        }.sorted { $0.processIdentifier < $1.processIdentifier }
        return try ProcessResourceInventory(
            capturedAt: capturedAt, logicalProcessorCount: logicalProcessorCount,
            owners: owners.sorted { $0.id < $1.id }, processes: processes,
            issues: Set(bindings.issues).sorted {
                ($0.processIdentifier, $0.reason.rawValue) < ($1.processIdentifier, $1.reason.rawValue)
            },
            knownTotal: sum(processes),
        )
    }

    static func sum(_ processes: [ProcessResourceUsage]) throws -> ProcessResourceMetrics {
        var cpu = 0.0
        var rss = 0
        var count = 0
        var footprint: UInt64? = processes.isEmpty ? nil : 0
        for case let metrics? in processes.map(\.metrics) {
            cpu += metrics.cpuPercent
            let addition = rss.addingReportingOverflow(metrics.rssKilobytes)
            guard cpu.isFinite, !addition.overflow else { throw ProcessSampleError.incompleteEvidence }
            rss = addition.partialValue
            count += 1
            if let value = metrics.footprintBytes, let total = footprint {
                let next = total.addingReportingOverflow(value)
                footprint = next.overflow ? nil : next.partialValue
            } else {
                footprint = nil
            }
        }
        if count != processes.count {
            footprint = nil
        }
        return ProcessResourceMetrics(
            cpuPercent: cpu,
            rssKilobytes: rss,
            processCount: count,
            footprintBytes: footprint,
        )
    }

    private static func validate(
        roots: [ProcessResourceRoot], owners: [ProcessResourceOwner], logicalProcessorCount: Int,
    ) throws {
        let identifiers = Set(owners.map(\.id))
        guard logicalProcessorCount > 0, !roots.isEmpty,
              identifiers.count == owners.count, !identifiers.contains(""),
              roots.allSatisfy({ $0.processIdentifier > 0 && $0.ownerIDs.isSubset(of: identifiers) })
        else { throw ProcessSampleError.incompleteEvidence }
    }

    private static func bind(
        roots: [ProcessResourceRoot], rows: [ProcessSnapshot.ProcessRow],
        before: [Int32: ProcessStartIdentity], after: [Int32: ProcessStartIdentity],
    ) -> RootBindings {
        var result = RootBindings()
        let identifiers = Set(rows.map(\.pid))
        for (pid, claims) in Dictionary(grouping: roots, by: \.processIdentifier) {
            result.ownerIDs[pid] = []
            if let reason = rootIssue(pid, claims: claims, identifiers: identifiers, before: before, after: after) {
                result.issues.append(ProcessResourceIssue(processIdentifier: pid, reason: reason))
                continue
            }
            result.scope.insert(pid)
            for claim in claims {
                if claim.expectedStart == nil {
                    result.issues.append(ProcessResourceIssue(processIdentifier: pid, reason: .unboundRoot))
                } else {
                    result.ownerIDs[pid, default: []].formUnion(claim.ownerIDs)
                }
            }
        }
        result.scope = ProcessSnapshot.scopePIDs(
            of: result.scope, childrenByParent: ProcessSnapshot.childrenByParent(in: rows),
        )
        return result
    }

    private static func rootIssue(
        _ pid: Int32, claims: [ProcessResourceRoot], identifiers: Set<Int32>,
        before: [Int32: ProcessStartIdentity], after: [Int32: ProcessStartIdentity],
    ) -> ProcessResourceIssue.Reason? {
        guard identifiers.contains(pid) else { return .missingRoot }
        let expected = Set(claims.compactMap(\.expectedStart))
        guard expected.count <= 1 else { return .conflictingRootIdentity }
        guard let start = before[pid], let end = after[pid] else { return .identityUnavailable }
        guard start == end, expected.isEmpty || expected.contains(start) else { return .identityChanged }
        return nil
    }

    private static func usage(
        _ row: ProcessSnapshot.ProcessRow, rows: [Int32: ProcessSnapshot.ProcessRow],
        bindings: inout RootBindings, before: [Int32: ProcessStartIdentity],
        after: [Int32: ProcessStartIdentity],
        footprint: UInt64?,
    ) -> ProcessResourceUsage {
        let stable = before[row.pid] != nil && before[row.pid] == after[row.pid]
        if !stable {
            let reason: ProcessResourceIssue.Reason = before[row.pid] == nil || after[row.pid] == nil
                ? .identityUnavailable : .identityChanged
            bindings.issues.append(ProcessResourceIssue(processIdentifier: row.pid, reason: reason))
        }
        return ProcessResourceUsage(
            processIdentifier: row.pid, parentIdentifier: row.parentPID,
            startIdentity: stable ? before[row.pid] : nil,
            metrics: stable ? ProcessResourceMetrics(
                cpuPercent: row.cpuPercent, rssKilobytes: row.rssKilobytes, processCount: 1, footprintBytes: footprint,
            ) : nil,
            ownerIDs: stable ? ownerIDs(
                for: row.pid, rows: rows, bindings: bindings.ownerIDs, before: before, after: after,
            ) : [],
        )
    }

    private static func ownerIDs(
        for process: Int32, rows: [Int32: ProcessSnapshot.ProcessRow], bindings: [Int32: Set<String>],
        before: [Int32: ProcessStartIdentity], after: [Int32: ProcessStartIdentity],
    ) -> [String] {
        var cursor = process
        while let row = rows[cursor] {
            // A stable descendant cannot prove its owner through a reused or unobserved parent.
            guard before[cursor] != nil, before[cursor] == after[cursor] else { return [] }
            if let owners = bindings[cursor] {
                return owners.sorted()
            }
            cursor = row.parentPID
        }
        return []
    }
}
